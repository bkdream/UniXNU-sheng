#!/bin/bash
set -euo pipefail
PAGE_SIZE="${PAGE_SIZE:-16k}"
RAM="${RAM:-12gb}"
DATA_GIB="${DATA_GIB:-102}"   # unixnu 分区 120 GiB - 16.39 GiB 根镜像 - 1 GiB 日志保留 = 可用上限约 102.6 GiB
ROOT="${CM_BUILD_DIR:-$(pwd)}"
WORK="$ROOT/work"
CORE_REF="e839161d2405ef2fcb4bea26ba72e6203aabc1bf"   # v1.0.2 companion-pins.toml
NM_REF="6e484f522ef620d1fa93a58a32f3f27ea054b43e"     # v1.0.2 配套的 NativeMetal
export UNIXNU_DATA_GIB="$DATA_GIB"
step(){ echo "== [${1}] ${2} @ $(date '+%H:%M:%S') =="; }

echo "== 环境概览 =="
echo "CPU/RAM: $(sysctl -n machdep.cpu.brand_string 2>/dev/null || sysctl -n hw.model) / $(sysctl -n hw.memsize | awk '{printf "%.1f GB", $1/1073741824}')"
df -h "$ROOT" | tail -1
echo "UNIXNU_UNIQUE_CHIP_ID: ${UNIXNU_UNIQUE_CHIP_ID:-<未设置>}"
echo "UNIXNU_LAB_PASSWORD: ${UNIXNU_LAB_PASSWORD:+<已设置>}${UNIXNU_LAB_PASSWORD:-<未设置>}"
echo "DATA_GIB=$DATA_GIB  UNIXNU_DATA_GIB=$UNIXNU_DATA_GIB"
echo "CORE_REF=$CORE_REF  NM_REF=$NM_REF"

export MAKEFLAGS="-j4 -l4"
export CARGO_BUILD_JOBS=4
export NINJA_STATUS="[%f/%t %r] "

dump_failure_logs() {
  rc=$?
  if [ $rc -ne 0 ]; then
    echo "== !! 构建失败，抓取子步骤日志 (exit=$rc) =="
    for f in $(find "$WORK/UniXNU/out" -name '*.log' -mmin -60 2>/dev/null | sort | tail -8); do
      echo "---- $f (tail 150) ----"
      tail -150 "$f" 2>/dev/null
    done
    echo "---- 最近修改的日志文件 ----"
    find "$WORK/UniXNU/out" -name '*.log' -mmin -60 2>/dev/null | sort | tail -25
  fi
  exit $rc
}
trap dump_failure_logs EXIT

rm -rf "$WORK"; mkdir -p "$WORK"; cd "$WORK"

step 1/7 "复制 device 源码"
rsync -a --exclude 'work/' "$ROOT/" device/
( cd device && git submodule update --init --recursive ) || true

step 1b/7 "把 board.toml 的 userdata 窗口改到 macOS 用的那个分区，并设置 Data 种子大小"
python3 - <<'PY'
import os, re, pathlib
p = pathlib.Path('device/board.toml')
t = p.read_text()
new_first, new_last = '32549632', '64007162'
m = re.search(r'\["userdata"\][^\[]*', t, re.S)
assert m, 'board.toml has no ["userdata"] section'
blk = m.group(0)
blk = re.sub(r'"first_lba"\s*=\s*\d+', '"first_lba" = ' + new_first, blk)
blk = re.sub(r'"last_lba"\s*=\s*\d+', '"last_lba" = ' + new_last, blk)
t = t[:m.start()] + blk + t[m.end():]
data_gib = os.environ.get('UNIXNU_DATA_GIB', '102')
m2 = re.search(r'\["?os_overrides"?\."macos-27\.3-26C5035r"\."payload"\."runtime"\][^\[]*', t, re.S)
assert m2, 'board.toml has no macOS payload.runtime section'
blk2 = m2.group(0)
blk2, count = re.subn(r'("?data_gib"?\s*=\s*)\d+', r'\g<1>' + data_gib, blk2)
assert count == 1, 'data_gib not found in macOS payload.runtime section'
t = t[:m2.start()] + blk2 + t[m2.end():]
p.write_text(t)
for l in t.splitlines():
    if 'first_lba' in l or 'last_lba' in l or '"userdata"' in l or 'data_gib' in l:
        print(l)
PY

step 2/7 "克隆依赖仓库（固定到 v1.0.2 companion-pins.toml）"
git init -q UniXNU
git -C UniXNU remote add origin https://github.com/UniXNU/UniXNU.git
git -C UniXNU fetch --depth 1 origin "$CORE_REF"
git -C UniXNU checkout -q FETCH_HEAD
echo "-- UniXNU HEAD: $(git -C UniXNU rev-parse --short HEAD) --"
git -C UniXNU submodule update --init --recursive --depth 1 || git -C UniXNU submodule update --init --recursive

git init -q NativeMetal
git -C NativeMetal remote add origin https://github.com/UniXNU/NativeMetal.git
git -C NativeMetal fetch --depth 1 origin "$NM_REF"
git -C NativeMetal checkout -q FETCH_HEAD
echo "-- NativeMetal HEAD: $(git -C NativeMetal rev-parse --short HEAD) --"

git clone --depth 1 https://github.com/UniXNU/uefi-sheng.git uefi-sheng
git -C uefi-sheng fetch --depth 1 origin f8cd5789f33614fabee0901fbb512b050efbaa58
git -C uefi-sheng checkout -q FETCH_HEAD
echo "-- uefi-sheng HEAD: $(git -C uefi-sheng rev-parse --short HEAD) --"

step 3/7 "选 Xcode（取本机已安装的最高版本）"
XC=$(python3 - <<'PY'
import glob, re
c = []
for p in glob.glob('/Applications/Xcode*.app'):
    m = re.search(r'Xcode[-_]?([0-9]+(?:\.[0-9]+)*)\.app$', p)
    v = tuple(int(x) for x in m.group(1).split('.')) if m else (0,)
    c.append((v, p))
c.sort()
print(c[-1][1] if c else '')
PY
)
[ -n "${XC:-}" ] && export DEVELOPER_DIR="$XC/Contents/Developer"
echo "DEVELOPER_DIR=$DEVELOPER_DIR"
xcodebuild -version

step 4/7 "装构建依赖（brew）"
brew install dtc llvm lld cmake mtools ninja bison pkgconf rustup unifdef openssl@3 zstd blacktop/tap/ipsw glslang

if ! python3 -c 'import sys; sys.exit(0 if sys.version_info[:2]>=(3,14) else 1)'; then
  echo "-- 当前 python3 低于 3.14，尝试 brew 安装 python@3.14 --"
  brew install python@3.14 || true
  P=$(brew --prefix python@3.14 2>/dev/null || true)
  [ -n "$P" ] && export PATH="$P/bin:$PATH"
fi
python3 -V

for v in 3.13 3.14 3.15 3.16; do
  s="$HOME/.pyenv/shims/python$v"
  if [ -e "$s" ]; then
    if ! "$s" --version >/dev/null 2>&1; then rm -f "$s"; echo "removed broken shim: $s"; fi
  fi
done
brew install python@3.13 || true

LLVM_PREFIX=$(brew --prefix llvm); LLD_PREFIX=$(brew --prefix lld); BISON_PREFIX=$(brew --prefix bison)
export PATH="$HOME/.cargo/bin:$BISON_PREFIX/bin:$PATH"
TK="$(pwd)/uefi-toolchain"; mkdir -p "$TK"
for n in clang llvm-lib llvm-rc llvm-nm llvm-objcopy; do ln -sf "$LLVM_PREFIX/bin/$n" "$TK/$n"; done
ln -sf "$LLD_PREFIX/bin/lld-link" "$TK/lld-link"
export CLANG_BIN="$TK/"
export NATIVE_METAL_DIR="$(pwd)/NativeMetal"
export UNIXNU_NATIVEMETAL_DIR="$(pwd)/NativeMetal"
RUST_CHANNEL=stable
[ -f NativeMetal/rust-toolchain.toml ] && RUST_CHANNEL=$(python3 -c "import tomllib,pathlib;print(tomllib.loads(pathlib.Path('NativeMetal/rust-toolchain.toml').read_text()).get('toolchain',{}).get('channel','stable'))")
echo "-- rust 通道: $RUST_CHANNEL --"
RUSTUP_BIN="$(command -v rustup || true)"
[ -n "$RUSTUP_BIN" ] || RUSTUP_BIN="/opt/homebrew/opt/rustup/bin/rustup"
if [ ! -x "$RUSTUP_BIN" ]; then brew install rustup || true; RUSTUP_BIN="/opt/homebrew/opt/rustup/bin/rustup"; fi
echo "rustup: $RUSTUP_BIN"
if [ ! -x "$HOME/.cargo/bin/cargo" ]; then
  "$RUSTUP_BIN" toolchain install "$RUST_CHANNEL" --profile minimal --component rust-src || true
fi
TC_ROOT="$HOME/.rustup/toolchains"
TC_DIR="$TC_ROOT/${RUST_CHANNEL}-aarch64-apple-darwin"
if [ ! -d "$TC_DIR" ]; then TC_DIR="$(ls -d "$TC_ROOT"/* 2>/dev/null | head -1 || true)"; fi
echo "toolchain dir: $TC_DIR"
mkdir -p "$HOME/.cargo/bin"
for b in cargo rustc rustdoc rustfmt; do
  if [ -x "$TC_DIR/bin/$b" ]; then ln -sf "$TC_DIR/bin/$b" "$HOME/.cargo/bin/$b"; fi
done
ln -sf "$RUSTUP_BIN" "$HOME/.cargo/bin/rustup"
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
hash -r 2>/dev/null || true
echo "rust 自检: cargo=$(command -v cargo || echo MISSING) rustc=$(command -v rustc || echo MISSING)"
if [ ! -x "$HOME/.cargo/bin/cargo" ] || [ ! -x "$HOME/.cargo/bin/rustc" ] || [ ! -x "$HOME/.cargo/bin/rustup" ]; then
  echo "ERROR: rust 代理缺失"; ls -l "$HOME/.cargo/bin" 2>/dev/null || true; "$TC_DIR/bin/cargo" --version || true; exit 1
fi
"$HOME/.cargo/bin/rustc" --version || { echo "ERROR: rustc 无法运行"; exit 1; }
df -h "$WORK" | tail -1

step 5/7 "预配置 + 拉取资源（大 IPSW，可能较久）"
cd UniXNU
export UNIXNU_ROOT="$(pwd)"
./unixnu defconfig sheng_macos_defconfig -D ../device --os macos-27
./unixnu fetch --os macos-27
python3 ../device/scripts/prepare-macos-install.py

step 5b/7 "把 UFS 驱动的根分区名改成 unixnu"
UFSH=$(grep -rl 'static const char wanted\[\] = "userdata"' "$WORK" 2>/dev/null | head -1)
if [ -z "${UFSH:-}" ]; then UFSH=$(grep -rl 'no userdata partition' "$WORK" 2>/dev/null | head -1); fi
echo "RootLayout.h -> ${UFSH:-NOT FOUND}"
if [ -n "${UFSH:-}" ]; then
  sed -i '' 's/static const char wanted\[\] = "userdata";/static const char wanted[] = "unixnu";/' "$UFSH"
  sed -i '' 's/*why = "no userdata partition";/*why = "no unixnu partition";/' "$UFSH" || true
  echo "--- 补丁后的关键行 ---"
  grep -n 'wanted\[\]' "$UFSH" || true
  grep -n 'no unixnu partition' "$UFSH" || true
  if grep -q 'static const char wanted\[\] = "unixnu";' "$UFSH"; then echo "PATCH OK"; else echo "PATCH MISSING"; exit 1; fi
else
  echo "ERROR: RootLayout.h 未找到"
  exit 1
fi
df -h "$WORK" | tail -1

step 6/7 "打包镜像"
cd ../device
scripts/package.sh --os macos-27 --page-size "$PAGE_SIZE" --ram "$RAM" --gpu-backend native --unixnu ../UniXNU --uefi ../uefi-sheng --init-data
df -h "$WORK" | tail -1

if [ "${SKIP_ROOT_IMAGE:-1}" = "1" ]; then
  step 7/7 "跳过根镜像生成（已有可用根镜像）"
else
step 7/7 "生成根镜像"
cd ../UniXNU
python3 - <<'PY'
import subprocess, sys
sys.path.insert(0, 'scripts')
from unixnu.cli import parser
from unixnu.config import Context
ctx = Context(parser().parse_args(['build','userdata','-D','../device','--os','macos-27']))
objects = []
for w in ctx.board['userdata']['windows']:
    objects += ['--object', f"{w['name']}.vroot={ctx.tree}/build/verified-root-{w['name']}/hashes.bin"]
subprocess.run(['./unixnu','build','userdata','--os','macos-27',*objects], check=True)
PY

OUT="$WORK/UniXNU/out/sheng/macos-27.3-26C5035r/sheng_macos/userdata"
ls -lh "$OUT" || true
df -h "$WORK" | tail -1
echo "== 压缩（稀疏保留） =="
zstd -T4 -1 --sparse "$OUT/userdata-root.img" -o "$ROOT/userdata-root.img.zst" || true
ls -lh "$ROOT/userdata-root.img.zst" 2>/dev/null || true
fi
step 8/8 "把 macOS 启动件取到产物目录"
for f in payload.img kernel.macho kernel.macho.adt package.manifest.json; do
  p=$(find "$WORK" -type f -name "$f" 2>/dev/null | head -1)
  if [ -n "${p:-}" ]; then cp -v "$p" "$ROOT/$f"; fi
done
if [ -f "$ROOT/payload.img" ]; then
  echo "-- payload 里的 EFI/UniXNU 内容 --"
  mdir -i "$ROOT/payload.img" ::/EFI/UniXNU/ || true
  mcopy -o -i "$ROOT/payload.img" ::/EFI/UniXNU/unixnu.toml "$ROOT/unixnu.toml" || true
fi
echo "-- 产物校验 --"
for f in payload.img kernel.macho kernel.macho.adt unixnu.toml userdata-root.img.zst; do
  if [ -f "$ROOT/$f" ]; then echo "$f $(wc -c < "$ROOT/$f") bytes $(shasum -a 256 "$ROOT/$f" | cut -d' ' -f1)"; fi
done
python3 - <<'PY'
import json, pathlib
m = json.loads((pathlib.Path(__import__('os').environ.get('CM_BUILD_DIR', '.')) / 'package.manifest.json').read_text())
seed = m['runtime']['inputs']['data_ramdisk']
old_210 = '5f18b80b4cb5f5ea4f918594239971dd59631ba08b62c4a9829fc00ca2b33f92'
print(f'== Data seed check: data_ramdisk={seed} ==')
if seed == old_210:
    raise SystemExit('FAIL: still the 210 GiB Data seed, macOS cannot create Data on a 120 GiB unixnu partition')
print('PASS: Data seed rebuilt (expected data_gib=%s)' % __import__('os').environ.get('UNIXNU_DATA_GIB', '102'))
PY
echo "== 全部完成 @ $(date '+%H:%M:%S') =="

