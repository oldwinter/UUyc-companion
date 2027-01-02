#!/bin/zsh
# 历史 Bug 静态防回归门禁（由真实 git 历史事故提炼，每条均可验证在对应修复前 commit 失败、当前分支通过）：
#   G1. 禁止在 Sources/UUDisplay/ 与 Vendor/*/Sources/ 使用 @State 属性包装器（ADR-0011：仅有 CLT 环境宏插件缺失会编译失败）
#   G2. 禁止在 Sources/UUDisplay/ 使用 Timer.scheduledTimer（v1.5.0 前 4a86831 事故：菜单栏跟踪阻塞 .default RunLoop 导致看门狗误杀）
#   G3. 禁止在 Watchdog.safeKillTarget 之外直接调用 kill(..., SIGKILL)（9ba47dc 事故：PID 复用误杀无关进程）
#   G4. 禁止非原子 ConfigStore.*.config = 赋值（d2ae0da 残留 Tour.swift:78 与 9ca3bf2 事故：RMW 竞态与静默丢错）
#   G5. 禁止在 Sources/UUDisplay/Log.swift 使用会抛未捕获 NSException 的 FileHandle.standardOutput.write（d2ae0da 事故：管道关闭崩溃）
#   G6. 禁止在 UI 退出入口（StatusBarController / SettingsWindow / menuQuitCompletely）抢在 coordinator.shutdown 之前调用 WatchdogAgent.stopForSession()（d2ae0da 事故：退屏失败时安全网已被卸载）
#   G7. 校验 clients/windows/uuyc-window-sync.ps1 的 PowerShell 5.1 关键不变量（UTF-8 BOM、显式 UTF-8 字节发送 JSON、Add-Type 重复执行保护、Expect100Continue=$false、排除 UURemoteServer）
#   G8. 校验 WindowSyncHTTP Content-Length 使用 addingReportingOverflow 防整数溢出（9ca3bf2 事故：未认证 SIGTRAP 崩溃）
#   G9. 架构去熵防回归：校验 SettingsPane 唯一定义于 Config.swift（禁止领域→UI 反向依赖与单测重复桩）、MarkerIO/isNoSuchFileError 唯一真相源、以及已清除死垫片不回流
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
FAIL=0

fail() {
  echo "❌ [GUARDRAIL FAIL] $1" >&2
  FAIL=1
}

pass() {
  echo "✅ [GUARDRAIL PASS] $1"
}

# G1: 禁止在非注释代码行使用 @State（允许 @StateObject）
G1_HITS=$(python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
dirs = [os.path.join(root, "Sources", "UUDisplay")]
vendor = os.path.join(root, "Vendor")
if os.path.isdir(vendor):
    for entry in os.listdir(vendor):
        sdir = os.path.join(vendor, entry, "Sources")
        if os.path.isdir(sdir):
            dirs.append(sdir)
pat = re.compile(r'@State\b')
for base in dirs:
    for dp, _, files in os.walk(base):
        for fn in sorted(files):
            if not fn.endswith(".swift"):
                continue
            p = os.path.join(dp, fn)
            with open(p, encoding="utf-8") as f:
                for idx, line in enumerate(f, 1):
                    code = line.split("//", 1)[0]
                    if pat.search(code):
                        print(f"{os.path.relpath(p, root)}:{idx}: {line.strip()}")
PY
)
if [[ -n "$G1_HITS" ]]; then
  fail "G1 (CLT-only build): 检测到 @State 属性包装器（请改用 ObservableObject / @StateObject）：\n$G1_HITS"
else
  pass "G1: 无 @State 属性包装器（兼容仅装 CLT 的 macOS 构建）"
fi

# G2: 禁止在 Sources/UUDisplay/ 使用 Timer.scheduledTimer（避免菜单栏跟踪期 .default RunLoop 冻结）
G2_HITS=$(python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
base = os.path.join(root, "Sources", "UUDisplay")
for dp, _, files in os.walk(base):
    for fn in sorted(files):
        if not fn.endswith(".swift"):
            continue
        p = os.path.join(dp, fn)
        with open(p, encoding="utf-8") as f:
            for idx, line in enumerate(f, 1):
                code = line.split("//", 1)[0]
                if "Timer.scheduledTimer" in code:
                    print(f"{os.path.relpath(p, root)}:{idx}: {line.strip()}")
PY
)
if [[ -n "$G2_HITS" ]]; then
  fail "G2 (Anti-RunLoop-freeze): Sources/UUDisplay/ 禁止使用 Timer.scheduledTimer（请改用 RunLoop.main.add(..., forMode: .common) 或 DispatchSourceTimer）：\n$G2_HITS"
else
  pass "G2: 无 Timer.scheduledTimer（已免疫菜单栏跟踪冻结误杀）"
fi

# G3: 禁止在 Watchdog.safeKillTarget 外直接发送 SIGKILL
G3_HITS=$(python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
base = os.path.join(root, "Sources", "UUDisplay")
pat = re.compile(r'\b(?:Darwin\.)?kill\s*\([^)]*SIGKILL')
for dp, _, files in os.walk(base):
    for fn in sorted(files):
        if not fn.endswith(".swift"):
            continue
        p = os.path.join(dp, fn)
        with open(p, encoding="utf-8") as f:
            for idx, line in enumerate(f, 1):
                code = line.split("//", 1)[0]
                if pat.search(code):
                    print(f"{os.path.relpath(p, root)}:{idx}: {line.strip()}")
PY
)
if [[ -n "$G3_HITS" ]]; then
  fail "G3 (Anti-PID-reuse): 禁止直接调用 kill(..., SIGKILL)（必须经由 Watchdog.safeKillTarget 做 proc_pidpath + startTime 校验）：\n$G3_HITS"
else
  pass "G3: 无绕过 Watchdog.safeKillTarget 的直接 SIGKILL 调用"
fi

# G4: 禁止非原子 .config = / .config.<prop> = 赋值（必须使用 ConfigStore.update / updateIf / tryUpdate）
G4_HITS=$(python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
base = os.path.join(root, "Sources", "UUDisplay")
pat = re.compile(r'\bconfig(?:\.[A-Za-z_][A-Za-z0-9_]*)*\s*=(?!=)')
for dp, _, files in os.walk(base):
    for fn in sorted(files):
        if not fn.endswith(".swift"):
            continue
        p = os.path.join(dp, fn)
        with open(p, encoding="utf-8") as f:
            for idx, line in enumerate(f, 1):
                code = line.split("//", 1)[0]
                if re.search(r'(?:store|ConfigStore\.shared)\.config(?:\.[A-Za-z_][A-Za-z0-9_]*)*\s*=(?!=)', code):
                    print(f"{os.path.relpath(p, root)}:{idx}: {line.strip()}")
PY
)
if [[ -n "$G4_HITS" ]]; then
  fail "G4 (ConfigStore atomicity): 禁止直接向 store.config 赋值（请使用 store.update / updateIf / tryUpdate）：\n$G4_HITS"
else
  pass "G4: 全部配置写入均走 ConfigStore 单锁原子 update 路径"
fi

# G5: 禁止在 Log.swift 使用非抛出 ObjC FileHandle.standardOutput.write（管道关闭时触发未捕获 NSException）
G5_HITS=$(python3 - "$ROOT" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, "Sources", "UUDisplay", "Log.swift")
if os.path.isfile(p):
    with open(p, encoding="utf-8") as f:
        for idx, line in enumerate(f, 1):
            code = line.split("//", 1)[0]
            if "FileHandle.standardOutput.write" in code:
                print(f"Sources/UUDisplay/Log.swift:{idx}: {line.strip()}")
PY
)
if [[ -n "$G5_HITS" ]]; then
  fail "G5 (SIGPIPE/EPIPE safety): Log.swift 禁止调用 FileHandle.standardOutput.write（请使用 POSIX Darwin.write）：\n$G5_HITS"
else
  pass "G5: Log.swift 已改用非抛出 POSIX Darwin.write"
fi

# G6: 禁止在 UI 退出入口抢先卸载看门狗（必须在 applicationShouldTerminate 收尾确认无待恢复标记后调用）
G6_HITS=$(python3 - "$ROOT" <<'PY'
import os, sys
root = sys.argv[1]
for rel in ("Sources/UUDisplay/StatusBarController.swift", "Sources/UUDisplay/SettingsWindow.swift"):
    p = os.path.join(root, rel)
    if not os.path.isfile(p):
        continue
    with open(p, encoding="utf-8") as f:
        for idx, line in enumerate(f, 1):
            code = line.split("//", 1)[0]
            if "WatchdogAgent.stopForSession" in code:
                print(f"{rel}:{idx}: {line.strip()}")
main_p = os.path.join(root, "Sources/UUDisplay/main.swift")
if os.path.isfile(main_p):
    with open(main_p, encoding="utf-8") as f:
        text = f.read()
    # menuQuitCompletely 不得提前调用 stopForSession
    import re
    m = re.search(r'func\s+menuQuitCompletely\s*\([^)]*\)\s*\{([^}]*)\}', text)
    if m and "stopForSession" in m.group(1):
        print("Sources/UUDisplay/main.swift: menuQuitCompletely calls WatchdogAgent.stopForSession before shutdown")
PY
)
if [[ -n "$G6_HITS" ]]; then
  fail "G6 (ADR-0007 quit safety): 禁止在 UI 退出按钮/菜单项提前停止看门狗（须在 coordinator.shutdown 完成后确认无未恢复标记再停止）：\n$G6_HITS"
else
  pass "G6: 看门狗仅在退出收尾确认屏幕已恢复后停止"
fi

# G7: Windows PowerShell 5.1 同步脚本不变量检查
G7_ERRS=$(python3 - "$ROOT" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, "clients", "windows", "uuyc-window-sync.ps1")
if not os.path.isfile(p):
    sys.exit(0)
raw = open(p, "rb").read()
if not raw.startswith(b"\xef\xbb\xbf"):
    print("missing UTF-8 BOM (EF BB BF) required by Windows PowerShell 5.1 for Chinese literals")
text = raw.decode("utf-8-sig")
if "Encoding]::UTF8.GetBytes" not in text:
    print("missing explicit [System.Text.Encoding]::UTF8.GetBytes(...) JSON body encoding for PS 5.1")
if '-as [type]' not in text:
    print("missing type-existence guard around Add-Type (crashes on 2nd run in same PS session)")
if 'Expect100Continue = $false' not in text:
    print("missing [System.Net.ServicePointManager]::Expect100Continue = $false")
if 'IndexOf("Server"' not in text:
    print("missing UURemoteServer exclusion in FindBestUURemoteWindow")
PY
)
if [[ -n "$G7_ERRS" ]]; then
  fail "G7 (Windows PS 5.1 hygiene): clients/windows/uuyc-window-sync.ps1 缺少关键防护：\n$G7_ERRS"
else
  pass "G7: clients/windows/uuyc-window-sync.ps1 通过 PS 5.1 BOM / UTF-8 / Add-Type / Expect100Continue / 进程过滤校验"
fi

# G8: WindowSyncServer.swift Content-Length 溢出保护
G8_ERRS=$(python3 - "$ROOT" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, "Sources", "UUDisplay", "WindowSyncServer.swift")
if os.path.isfile(p):
    text = open(p, encoding="utf-8").read()
    if "addingReportingOverflow" not in text:
        print("WindowSyncServer.swift missing addingReportingOverflow guard on Content-Length")
PY
)
if [[ -n "$G8_ERRS" ]]; then
  fail "G8 (HTTP overflow guard): $G8_ERRS"
else
  pass "G8: WindowSyncHTTP.parseRequest 已包含 Content-Length 整数溢出防护"
fi

# G9: 架构边界与去熵防回归检查（唯一 SettingsPane 声明、MarkerIO/isNoSuchFileError 单一真相源、已删死垫片禁回流）
G9_ERRS=$(python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
errs = []

def iter_swift(rel_dir):
    base = os.path.join(root, rel_dir)
    if not os.path.isdir(base):
        return
    for dp, _, files in os.walk(base):
        for fn in sorted(files):
            if fn.endswith(".swift"):
                yield os.path.join(dp, fn)

# 1. SettingsPane 必须唯一定义于 Sources/UUDisplay/Config.swift（防止 Coordinator -> SettingsWindow 反向依赖或 tests/ 重复桩）
pane_decls = []
for rel_dir in ("Sources/UUDisplay", "tests"):
    for p in iter_swift(rel_dir):
        text = open(p, encoding="utf-8").read()
        for idx, line in enumerate(text.splitlines(), 1):
            code = line.split("//", 1)[0]
            if re.search(r'\benum\s+SettingsPane\b', code):
                pane_decls.append(f"{os.path.relpath(p, root)}:{idx}")
if pane_decls != ["Sources/UUDisplay/Config.swift:" + pane_decls[0].split(":")[1]] if pane_decls else True:
    if len(pane_decls) != 1 or not pane_decls[0].startswith("Sources/UUDisplay/Config.swift:"):
        errs.append(f"SettingsPane must be declared only in Sources/UUDisplay/Config.swift, found: {pane_decls}")

# 2. 禁止重复定义 StrictMarkerLoadResult 或多处复制 isNoSuchFileError
strict_marker_hits = []
enoent_impls = []
for p in iter_swift("Sources/UUDisplay"):
    rel = os.path.relpath(p, root)
    for idx, line in enumerate(open(p, encoding="utf-8"), 1):
        code = line.split("//", 1)[0]
        if re.search(r'\benum\s+StrictMarkerLoadResult\b', code):
            strict_marker_hits.append(f"{rel}:{idx}")
        if re.search(r'\bfunc\s+isNoSuchFileError\b', code):
            enoent_impls.append(f"{rel}:{idx}")
if strict_marker_hits:
    errs.append(f"Duplicate StrictMarkerLoadResult found (use MarkerIO/MarkerLoadResult): {strict_marker_hits}")
allowed_enoent = {"Sources/UUDisplay/Config.swift", "Sources/UUDisplay/PhysicalDisplays.swift"}
bad_enoent = [x for x in enoent_impls if x.split(":")[0] not in allowed_enoent]
if bad_enoent or len(enoent_impls) > 2:
    errs.append(f"Unexpected duplicate isNoSuchFileError definitions: {enoent_impls}")

# 3. 禁止已清除死垫片回流
banned_patterns = [
    ("Sources/UUDisplay/AboutWindow.swift", r'\bfunc\s+setUpDebugLabels\b', "AboutPage.setUpDebugLabels"),
    ("Sources/UUDisplay/DisplayManager.swift", r'\bstatic\s+func\s+isVirtual\b', "DisplayManager.isVirtual"),
    ("Sources/UUDisplay/DisplayManager.swift", r'\bstatic\s+func\s+onlineDisplays\b', "DisplayManager.onlineDisplays"),
    ("Sources/UUDisplay/DisplayManager.swift", r'\bfunc\s+retryRecovery\b', "DisplayManager.retryRecovery"),
    ("Sources/UUDisplay/Coordinator.swift", r'\bfunc\s+applySlot\b', "Coordinator.applySlot"),
    ("Sources/UUDisplay/Coordinator.swift", r'\bfunc\s+retryRecovery\b', "Coordinator.retryRecovery"),
    ("Sources/UUDisplay/PhysicalDisplays.swift", r'\bstatic\s+func\s+restoreIds\b', "PhysicalDisplays.restoreIds"),
    ("Sources/UUDisplay/SetupWizard.swift", r'\bfunc\s+load\s*\(\s*\)', "WizardModel.load"),
]
for rel, pat, label in banned_patterns:
    p = os.path.join(root, rel)
    if not os.path.isfile(p):
        continue
    for idx, line in enumerate(open(p, encoding="utf-8"), 1):
        code = line.split("//", 1)[0]
        if re.search(pat, code):
            errs.append(f"Deleted dead shim reintroduced ({label}) at {rel}:{idx}")

for e in errs:
    print(e)
PY
)
if [[ -n "$G9_ERRS" ]]; then
  fail "G9 (Architecture de-entropy): 检测到架构边界退化或死垫片回流：\n$G9_ERRS"
else
  pass "G9: 架构边界（SettingsPane 唯一域归属、MarkerIO 单一真相源）与已删死垫片防回流校验通过"
fi

if [[ "$FAIL" -ne 0 ]]; then
  exit 1
fi
echo "ALL GUARDRAILS PASSED"
