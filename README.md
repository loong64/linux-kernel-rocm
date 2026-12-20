# Linux Kernel for ROCm on LoongArch64 (`loong64`)

本仓库为 [amd.loong64.com](https://amd.loong64.com/) 与 [loong64/TheRock](https://github.com/loong64/TheRock) 提供 **LoongArch64（16KB 页大小）** 的 Linux `6.18` 内核补丁、默认配置、容器化构建脚本及预编译内核包（`deb` / `rpm`），包含 16KB 主机页下 AMD ROCm / KFD 与龙芯平台硬件相关修复。

## 预编译内核包

从 [Releases](https://github.com/loong64/linux-kernel-rocm/releases) 下载对应发行版的压缩包（版本号与内核版本一致）：

- **DEB**：Debian 13 (`debian-trixie`)、Loongnix 25 (`loongnix-25`)
- **RPM**：Anolis OS 23 (`anolis-23`)、Loongnix Server 23 (`loongnix-23`)、Kylin V11 (`kylin-11`)、OpenCloudOS 9 (`opencloudos-9`)、OpenCloudOS Stream 23 (`opencloudos-23`)、openEuler 24.03 (`openeuler-24`)

解压后安装：

```bash
# DEB
sudo apt install ./linux-image-*.deb ./linux-headers-*.deb

# RPM
sudo dnf install ./kernel-6.18*.rpm ./kernel-devel-*.rpm
```

重启选择 `6.18.15-rocm-loong64` 内核即可。

## 容器化构建

准备原始源码包 `sources/tarballs/linux_6.18.15.orig.tar.xz`（可从对应 Release 下载），传入任意 DEB / RPM 容器镜像即可构建：

```bash
# 构建单个镜像（自动识别 deb / rpm）
./scripts/build.sh ghcr.io/loong64/debian:trixie --name debian-trixie
./scripts/build.sh ghcr.io/loong64/anolis:23 --name anolis-23 --pull

# 批量构建 configs/images.list 中的全部镜像
./scripts/build-all.sh -- --pull
```

## 补丁来源与鸣谢

- **Linux 上游内核**：原始源码及大页 AMD KFD / ROCm、Motorcomm YT6801、Loongson-3C6000 PCIe 等修复均来自 [Linux Kernel](https://www.kernel.org/)（[torvalds/linux.git](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git)）及 IBM、AMD、AOSC OS 等社区贡献者。
- **Debian Kernel Team**：默认 `loong64` 内核配置及 `patches/debian/` 基础补丁集源自 Debian `linux`（`6.18` / `trixie-backports`）源码包：
  - Salsa 仓库：https://salsa.debian.org/kernel-team/linux
  - 软件包追踪页：https://tracker.debian.org/pkg/linux
  - `trixie-backports` 源码包：https://packages.debian.org/source/trixie-backports/linux

## 相关项目

- https://amd.loong64.com/
- https://github.com/loong64/TheRock
