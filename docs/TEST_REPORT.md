# Local test report — 2026-11-10

Base: supplied `nokvm-reinstall-extended.zip` with original Git history.
Host: Debian 13 (trixie), amd64.

## Executed

- `make check`: **26 Python unittest tests passed**.
- Bash/Sh syntax checks passed on scripts; static takeover helper compiled
  with `gcc -static`, passed self-test and rejected non-PID-1 execution.
- Mocked GRUB arm/disarm, dangerous target path refusal, RPM repo GPG refusal,
  pinned digest requirement, rollback exact-file restoration + symlink refusal,
  and takeover opt-in refusal were exercised.
- `git fsck --full`, worktree cleanliness and archive integrity are checked at
  packaging time.

## NOT executed in this environment

- ShellCheck: not installed locally (installed in GitHub Actions CI).
- Alpine rescue build and DNF runtime OCI export: no external DNS/network.
- QEMU BIOS/UEFI rescue boot, SSH and full install: QEMU is not installed.
- Real Proxmox package installation/bridge migration: no disposable test VM.
- `kexec execute`, real PID 1 takeover, physical device reinstallation.

Tests provide evidence of regression guards, **not** of target first-boot
reliability. All high-risk paths remain experimental pending VM and hardware
acceptance.
