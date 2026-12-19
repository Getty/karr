# Windows: karr.exe and its installer

The Windows route is built by hand on a Windows machine and measured on real
hardware (Windows 11). No CI builds it yet. The how lives in the comments of
`scripts/build-binary.sh` (Windows branch), `scripts/windows/dll-deps.pl`,
`scripts/windows/karr.iss` and `scripts/windows/build-installer.sh`; read those,
this file keeps what they do not say.

## Build
Git Bash or MSYS2 bash with Strawberry Perl first on `PATH`:
`bash scripts/build-binary.sh` writes `karr.exe`. Default is `pp --gui` (no
console window when a hook starts it); `KARR_BIN_GUI=0` builds a console exe.

The `-l` DLLs are not a fixed list. A scan pass (`pp -p -z 0`) writes an archive,
`dll-deps.pl --bundle` walks its imports, the real build packs the hits. Measured:
`libcrypto-3-x64__`, `libssl-3-x64__`, `libssh2-1__`, `zlib1__` (libgit2),
`libffi-8__` (FFI::Platypus), `liblzma-5__` (Compress::Raw::Lzma). The last one
was missing from the first prototype and neither `verify-binary.sh` nor a normal
run noticed. The pp loader itself carries `perl5xx.dll`, `libgcc_s_seh-1`,
`libstdc++-6` and `libwinpthread-1`.

## Verify
Run `verify-binary.sh` with a `PATH` that has no Strawberry and no MSYS2
`/ucrt64/bin` or `/mingw64/bin`: same-named DLLs there hide a missing one.
`perl scripts/windows/dll-deps.pl --check karr.exe` is the counterpart of
`check-binary-libs.sh`.

## Installer
`bash scripts/windows/build-installer.sh` (Inno Setup 6.3+ or 7, ISCC). Admin
install (Program Files, `PATH` in HKLM) or per-user (HKCU); uninstall removes the
`PATH` entry again; the PAR cache is pre-warmed. Measured on Windows 11 with
Inno Setup 7.1.1: install, update and uninstall in both modes, `PATH`
byte-identical afterwards.

## Windows traps (measured)
- **First start is slow.** Empty PAR cache: 40-110 s (unpacking plus Defender);
  warm: about 2 s. Even the perl CLI needs about 2 s for `--version` there. An
  agent hook with a 30 s timeout fails on the first start, so the installer warms
  the cache, but only for the installing user. The cache sits in
  `%TEMP%\par-<user>\cache-<sha>` and stays after uninstall.
- **PowerShell 5.1 does not wait for a GUI exe.** `& karr.exe ...` returns at
  once, `$LASTEXITCODE` is stale, `$x = karr ...` stays empty, and parallel runs
  collide in the PAR cache (`Permission denied` on `...\par-...\xxxx.pm`). Use
  `| Out-String`, `cmd /c` or `Start-Process -Wait`. Git Bash waits correctly;
  the console exe has no such problem.
- **git CLI fallback.** `_run_git` (open3) starts `git.exe` from the GUI exe with
  a new console each time. Whether it flashes visibly is untested (VNC test on
  the agent desktop pending).
- **HTTPS.** The bundled libgit2 (Strawberry's OpenSSL) finds no CA store.
  `SSL_CERT_FILE` in the environment helps; otherwise only the CLI fallback works.
- **MSYS argument rewriting.** An argument starting with `/` becomes a path
  (`MSYS2_ARG_CONV_EXCL='*'`, or `-D`/`-O` instead of `/D`/`/O`). Windows perl
  returns CRLF in `$(...)`.
- **Silent update** aborts with rc=5 while karr is running.

## Open
- One `--gui` exe or an added console exe: maintainer decision on k363 pending.
- Built only by hand on a Windows machine, not in CI.
