# IncuShlii Debian / Ubuntu ZFS 构建

在 GitHub Actions 的目标发行版容器内为指定内核构建。支持两个手动入口。只生成构建产物，不连接节点、不安装到宿主机、不自动升级存储池。

| Actions 入口 | 镜像 | 默认值 | 默认 Release 标签 |
| --- | --- | --- | --- |
| Build Debian ZFS modules | bookworm (12)、trixie (13) | distro、all、amd64 arm64 | Debian-ZFS |
| Build Ubuntu ZFS modules | jammy (22.04)、noble (24.04)、resolute (26.04)、stonking (26.10) | 官方最新稳定版、全部 generic、amd64 和 arm64 | Ubuntu-ZFS-<版本> |

## 第一次运行

在 Actions 中选对应入口，点击 Run workflow。可先勾选 `plan_only`，在 Summary 查看将要编译的文件名。取消勾选后才会启动矩阵。默认不发布，成功产物在 Artifacts 中保留 14 天。

Ubuntu 每次选择一个系统版本，默认 noble。自动解析一次 [OpenZFS 最新正式版](https://github.com/openzfs/zfs/releases/latest)，所有任务使用同一版本和源码摘要。默认 Release 按版本隔离，例如 `Ubuntu-ZFS-2.4.5`。选择自定义标签时请注意单个 Release 的资产数量限制。旧标签和现有节点不会被自动修改。

先用 `plan_only` 检查规模。完整构建可能耗时较长。发布需要手动勾选 `publish_release`，每次运行都会重新检查上游版本。在测试节点验证实际加载的模块、重启和存储池导入后再用于现有节点。

## 版本与格式

- Debian 的 `distro` 保留旧部署脚本兼容格式。在构建容器内使用发行版 zfs-dkms 构建，产物为 `zfs-modules-<kernel>.tar.gz`，内有 `modules/*.ko*` 和 `metadata.txt`。节点仍需自行提供匹配的用户态工具。旧包名不含 ZFS 版本，更新相同内核时需手动关闭跳过选项。
- Ubuntu 固定使用 latest，Debian 完整包可选 `latest` 或 `2.4.5`。前者在规划时从 [OpenZFS 稳定发布](https://github.com/openzfs/zfs/releases/latest) 解析一次正式版本和 GitHub 资产 SHA-256，排除预发布和非标准版本号。后者固定源码摘要。构建时校验源码，使用官方 native-deb-kmod 和 native-deb-utils。若上游变更包名或依赖，构建应失败并等待复核。
- 完整包名为 `openzfs-<版本>-<发行版>-<代号>-<架构>-<完整内核>.tar.gz`。每包包含模块、工具、ZED 和运行库共 8 个 DEB，以及 metadata.txt 和 SHA256SUMS。构建环境可能用到 DKMS 打包工具，产物不包含 DKMS 源码包。Debian 完整包会将默认标签自动切到 `Debian-OpenZFS`。Ubuntu 完整包不能使用旧 Debian-ZFS 标签。
- 完整包需要单独适配节点安装器。不能直接用旧模块解压逻辑，也不要未经检查在运行中的节点覆盖系统包。检查模块搜索优先级、Secure Boot 签名、系统原有 ZFS 包冲突、内核更新和回滚条件。校验文件用于检查完整性，不提供独立来源签名。这里不做节点部署或 DKMS 自动重建。

## 内核选择

规划时读取对应容器架构 APT 索引里的 linux-headers 包。构建指定 KVERS、KSRC 和 KOBJ，不使用 GitHub Runner 的宿主内核。内核必须精确匹配目标机的 `uname -r`、架构与发行版。没有匹配项时不会替换成相邻版本。

### Ubuntu

自动构建所选镜像的软件源中所有形如 `6.8.0-155-generic` 的具体头文件版本，包括 GA 和 HWE。排除元包、generic-64k、低延迟和厂商内核。只要两个架构中有一个缺少可用版本，规划就会报错。没有发行版历史归档回溯，已从 APT 下架的版本无法通过此扫描发现。

按架构分别排序，每四个内核组成一个任务，共用源码下载和用户态编译，每个内核独立构建模块并生成单独的压缩包。每次最多并行六个任务。构建前检查 Release 中的同版本同名包，默认只补缺失目标。失败时不发布本轮产物。可用版本随软件源变化，发现头文件不等于已完成编译或验证模块加载。

### Debian

| kernels | 行为 |
| --- | --- |
| latest | 每个入选系列和类型取最新一个 |
| latest-3 | 每组取最新三个，可改为 latest-1 到 latest-99 |
| all | 取当前索引可见、符合类型的所有版本 |
| 具体内核列表 | 空格或逗号分隔，例如 `6.1.0-37-amd64,6.1.0-37-cloud-amd64` |

- Debian 分普通、cloud 两组，保留 amd64 和 arm64 后缀，支持带 +deb13 的 ABI，过滤元包、common 和 rt。使用镜像默认软件源，不保证已下架版本或 backports 可用。
- 手填版本至少要在一个所选架构上有对应头文件。需要保证双架构都有时请核对规划列表。

### 两个入口的共同选项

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
