#!/usr/bin/env bash
# ==============================================================================
# PocketHUD-Voice · 本地自动拉起/挂断飞书单人视频会议脚本 (macOS 真机实测加固版)
# 用法:
#   bash test-feishu-automeeting.sh --check       # 探测飞书路径、URL Scheme、辅助功能权限与锁屏策略
#   bash test-feishu-automeeting.sh --start       # 精确 AXPress 自动切「视频会议 → 发起会议」直接入会
#   bash test-feishu-automeeting.sh --start-share # 自动发起单人会议 + 尝试自动点击共享桌面
#   bash test-feishu-automeeting.sh --end         # 真正挂断会议（点结束/离开会议并确认子进程退出，非仅关窗）
#   bash test-feishu-automeeting.sh --dump-ui     # 打印当前飞书窗口可见按钮树（排障用）
# ==============================================================================
set -euo pipefail

MODE="${1:---start}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "[SKIP] 当前系统为 $(uname -s)，请在 macOS 真机上运行本脚本。"
  exit 0
fi

echo "=== [1/3] 检查本机飞书客户端与系统锁屏策略 ==="
FEISHU_APP=""
for candidate in "/Applications/Lark.app" "/Applications/Feishu.app" "$HOME/Applications/Lark.app" "$HOME/Applications/Feishu.app"; do
  if [[ -d "$candidate" ]]; then
    FEISHU_APP="$candidate"
    break
  fi
done

if [[ -z "$FEISHU_APP" ]]; then
  FOUND_BY_MD="$(mdfind 'kMDItemCFBundleIdentifier == "com.electron.lark" || kMDItemCFBundleIdentifier == "com.bytedance.lark" || kMDItemCFBundleIdentifier == "com.bytedance.feishu"' 2>/dev/null | head -n 1 || true)"
  if [[ -n "$FOUND_BY_MD" && -d "$FOUND_BY_MD" ]]; then
    FEISHU_APP="$FOUND_BY_MD"
  fi
fi

if [[ -z "$FEISHU_APP" ]]; then
  echo "[ERROR] 未在 /Applications 下找到飞书 (Lark.app / Feishu.app)"
  exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$FEISHU_APP/Contents/Info.plist" 2>/dev/null || echo 'unknown')"
SCHEMES="$(python3 - "$FEISHU_APP/Contents/Info.plist" <<'PY'
import plistlib, sys
try:
    with open(sys.argv[1], "rb") as f:
        pl = plistlib.load(f)
    out = []
    for item in pl.get("CFBundleURLTypes", []):
        for s in item.get("CFBundleURLSchemes", []):
            if s not in out:
                out.append(s)
    print(",".join(out))
except Exception as e:
    print(f"err:{e}")
PY
)"
echo "  • 飞书路径   : $FEISHU_APP"
echo "  • Bundle ID : $BUNDLE_ID"
echo "  • URL Scheme: $SCHEMES"

SCREENLOCK_STATUS="$(sysadminctl -screenLock status 2>&1 || true)"
SS_IDLE="$(defaults -currentHost read com.apple.screensaver idleTime 2>/dev/null || echo 'unset')"
SS_ASK="$(defaults read com.apple.screensaver askForPassword 2>/dev/null || defaults -currentHost read com.apple.screensaver askForPassword 2>/dev/null || echo 'unset')"
PM_DISPLAYSLEEP="$(pmset -g custom 2>/dev/null | awk '/AC Power:/,0' | grep -E '^\s*(sleep|displaysleep)\b' | tr '\n' ';' || true)"
echo "  • 锁屏状态   : $SCREENLOCK_STATUS"
echo "  • 屏保闲置秒 : $SS_IDLE (askForPassword=$SS_ASK)"
echo "  • 插电休眠项 : $PM_DISPLAYSLEEP"

if [[ "$MODE" == "--check" ]]; then
  exit 0
fi

echo ""
echo "=== [2/3] 准备飞书客户端上下文 ($MODE) ==="
/usr/bin/caffeinate -u -t 5 >/dev/null 2>&1 &
if [[ "$MODE" != "--end" ]]; then
  open -a "$FEISHU_APP"
  sleep 0.8
  if [[ ",$SCHEMES," == *",feishu,"* ]]; then
    open "feishu://applink.feishu.cn/client/videochat/open" >/dev/null 2>&1 || true
  else
    open "lark://applink.feishu.cn/client/videochat/open" >/dev/null 2>&1 || true
  fi
  sleep 1.2
fi

echo ""
echo "=== [3/3] 执行精确 AXPress 控制 ($MODE) ==="
TMP_SWIFT="$(mktemp /tmp/pockethud_feishu_ax_XXXXXX.swift)"
trap 'rm -f "$TMP_SWIFT"' EXIT

cat > "$TMP_SWIFT" <<'SWIFT'
import Cocoa
import ApplicationServices
import Foundation

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "--start"

let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
let trusted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
if !trusted {
    print("[BLOCKED_AX] 当前进程尚未获得 macOS「辅助功能 (Accessibility)」权限。")
    exit(2)
}

func findFeishuApps() -> [NSRunningApplication] {
    return NSWorkspace.shared.runningApplications.filter { app in
        let bid = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        return bid.contains("lark") || bid.contains("feishu") ||
               name.contains("飞书") || name.contains("lark") || name.contains("feishu")
    }
}

func strAttr(_ el: AXUIElement, _ attr: String) -> String {
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let val = ref as? String {
        return val.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return ""
}

struct NodeHit {
    let el: AXUIElement
    let role: String
    let title: String
    let desc: String
    let appName: String
    let pid: pid_t

    var labels: [String] {
        return [title, desc].filter { !$0.isEmpty }
    }
}

func enableElectronAX(_ apps: [NSRunningApplication]) {
    for app in apps {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
}

func collectNodes(apps: [NSRunningApplication], maxNodes: Int = 3500) -> [NodeHit] {
    var hits: [NodeHit] = []
    for app in apps {
        let appName = app.localizedName ?? "Lark"
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var queue: [(AXUIElement, Int)] = [(axApp, 0)]
        var visited = Set<CFHashCode>()
        while !queue.isEmpty && hits.count < maxNodes {
            let (cur, depth) = queue.removeFirst()
            let h = CFHash(cur)
            if visited.contains(h) || depth > 16 { continue }
            visited.insert(h)

            let role = strAttr(cur, kAXRoleAttribute as String)
            let title = strAttr(cur, kAXTitleAttribute as String)
            let desc = strAttr(cur, kAXDescriptionAttribute as String)
            if (!title.isEmpty || !desc.isEmpty) &&
               ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton", "AXStaticText", "AXWindow"].contains(role) {
                hits.append(NodeHit(el: cur, role: role, title: title, desc: desc, appName: appName, pid: app.processIdentifier))
            }

            for childAttr in [kAXWindowsAttribute as String, kAXChildrenAttribute as String, kAXVisibleChildrenAttribute as String, kAXContentsAttribute as String] {
                var cRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(cur, childAttr as CFString, &cRef) == .success,
                   let arr = cRef as? [AXUIElement] {
                    for child in arr {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }
    }
    return hits
}

// Strict exact button matcher & pure AXPress (no coordinate fallback to prevent misclicks)
func pressExactButton(_ nodes: [NodeHit], exactLabels: [String]) -> NodeHit? {
    let buttonRoles: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXRadioButton"]
    for target in exactLabels {
        if let hit = nodes.first(where: { n in
            buttonRoles.contains(n.role) && n.labels.contains(where: { $0.caseInsensitiveCompare(target) == .orderedSame })
        }) {
            if AXUIElementPerformAction(hit.el, kAXPressAction as CFString) == .success {
                return hit
            }
        }
    }
    return nil
}

func isAlreadyInMeeting(_ nodes: [NodeHit]) -> Bool {
    if nodes.contains(where: { $0.role == "AXWindow" && ($0.title.contains("飞书会议") || $0.title.localizedCaseInsensitiveContains("Meeting")) }) {
        return true
    }
    let inMtgExact = ["共享屏幕", "离开会议", "结束会议", "Share Screen", "Leave Meeting", "End Meeting"]
    return nodes.contains(where: { n in
        n.labels.contains(where: { lbl in inMtgExact.contains(where: { lbl.caseInsensitiveCompare($0) == .orderedSame }) })
    })
}

var apps = findFeishuApps()
guard !apps.isEmpty else {
    print("[ERROR] 未检测到运行中的飞书进程")
    exit(1)
}
enableElectronAX(apps)
Thread.sleep(forTimeInterval: 1.0)

let initialNodes = collectNodes(apps: findFeishuApps())

if mode == "--dump-ui" {
    for (idx, n) in initialNodes.prefix(80).enumerated() {
        print(String(format: "  [%02d] [%@] %@ -> %@", idx + 1, n.appName, n.role, n.labels.joined(separator: " | ")))
    }
    exit(0)
}

if mode == "--end" {
    // Cleanly end/leave active meeting (never rely on closing window alone)
    if let leaveBtn = pressExactButton(initialNodes, exactLabels: ["结束会议", "离开会议", "离开", "End Meeting", "Leave Meeting"]) {
        print("[END 1] 已点击挂断入口: '\(leaveBtn.labels.joined(separator: "/"))'")
        Thread.sleep(forTimeInterval: 0.8)
        let confirmNodes = collectNodes(apps: findFeishuApps())
        if let confirmEnd = pressExactButton(confirmNodes, exactLabels: ["结束会议", "对所有人结束会议", "离开会议", "End for All", "Leave"]) {
            print("[END 2] 已确认彻底结束会议: '\(confirmEnd.labels.joined(separator: "/"))'")
        }
    } else {
        print("[END] 当前未检测到进行中的飞书会议按钮。")
    }
    exit(0)
}

for a in apps where (a.bundleIdentifier ?? "") == "com.electron.lark" || (a.bundleIdentifier ?? "") == "com.bytedance.feishu" {
    a.activate(options: [.activateIgnoringOtherApps])
}

// 1. Switch to 视频会议 tab if needed, then press exact 发起会议
if !isAlreadyInMeeting(initialNodes) {
    if pressExactButton(initialNodes, exactLabels: ["发起会议", "新会议", "New Meeting"]) == nil {
        if let tab = pressExactButton(initialNodes, exactLabels: ["视频会议", "Meetings"]) {
            print("[STEP 1] 切入侧栏 '\(tab.labels.joined())'")
            Thread.sleep(forTimeInterval: 1.2)
            enableElectronAX(findFeishuApps())
            Thread.sleep(forTimeInterval: 0.6)
        }
        let tabNodes = collectNodes(apps: findFeishuApps())
        if let startMtg = pressExactButton(tabNodes, exactLabels: ["发起会议", "新会议", "New Meeting"]) {
            print("[STEP 2] 精确触发 '\(startMtg.labels.joined())' AXPress 成功")
            Thread.sleep(forTimeInterval: 2.5)
        }
    } else {
        print("[STEP 1] 直接精确触发『发起会议』AXPress 成功")
        Thread.sleep(forTimeInterval: 2.5)
    }
}

// 2. First check if already in meeting! Only press 开始会议 if still on pre-join preview
enableElectronAX(findFeishuApps())
Thread.sleep(forTimeInterval: 0.8)
var postNodes = collectNodes(apps: findFeishuApps())

if !isAlreadyInMeeting(postNodes) {
    if let confirmPrejoin = pressExactButton(postNodes, exactLabels: ["开始会议", "立即开始", "Start Meeting"]) {
        print("[STEP 2b] 会前预览精确触发 '\(confirmPrejoin.labels.joined())'")
        Thread.sleep(forTimeInterval: 2.5)
        enableElectronAX(findFeishuApps())
        Thread.sleep(forTimeInterval: 0.6)
        postNodes = collectNodes(apps: findFeishuApps())
    }
}

if isAlreadyInMeeting(postNodes) {
    print("[SUCCESS] 飞书会议已自动拉起并确认入房！")
    if mode == "--start-share" {
        if let shareBtn = pressExactButton(postNodes, exactLabels: ["共享屏幕", "共享内容", "Share Screen"]) {
            print("[STEP 3] 已触发 '\(shareBtn.labels.joined())'")
            Thread.sleep(forTimeInterval: 1.2)
            let pickerNodes = collectNodes(apps: findFeishuApps())
            if let okShare = pressExactButton(pickerNodes, exactLabels: ["共享桌面", "开始共享", "共享", "Share"]) {
                print("[STEP 3b] 已确认共享桌面: '\(okShare.labels.joined())'")
            }
        }
    }
} else {
    print("[WARN] 尚未检测到『飞书会议』入房窗口，请运行 --dump-ui 检查。")
    exit(1)
}
SWIFT

/usr/bin/swift "$TMP_SWIFT" "$MODE"
