# Linux Kernel for ROCm on LoongArch64 (`loong64`)

本仓库为 [amd.loong64.com](https://amd.loong64.com/) 与 [loong64/TheRock](https://github.com/loong64/TheRock) 提供 LoongArch64 内核补丁、配置、容器化构建脚本及预编译内核包（`deb` / `rpm`）。

## 安装

从 [Releases](https://github.com/loong64/linux-kernel-rocm/releases) 下载对应发行版压缩包，解压后安装：

```bash
# DEB
sudo apt install ./linux-image-*.deb ./linux-headers-*.deb

# RPM
sudo dnf install ./kernel-6.18*.rpm ./kernel-devel-*.rpm
```

## 构建

传入任意 DEB / RPM 容器镜像即可构建（源码包会自动下载）：

```bash
./scripts/build.sh ghcr.io/loong64/debian:trixie --name debian-trixie
./scripts/build.sh ghcr.io/loong64/anolis:23 --name anolis-23 --pull
./scripts/build-all.sh -- --pull
```

## 鸣谢

- [Linux Kernel](https://www.kernel.org/)（[torvalds/linux.git](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git)）
- [Debian Kernel Team](https://salsa.debian.org/kernel-team/linux)（[Debian Tracker](https://tracker.debian.org/pkg/linux) / [trixie-backports](https://packages.debian.org/source/trixie-backports/linux)）
- IBM、AMD、AOSC OS 等社区贡献者
