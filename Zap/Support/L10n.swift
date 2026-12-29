import Foundation

/// Simplified Chinese UI copy. The app targets zh-Hans-SG and does not
/// switch language with the system: every user-facing string lives here.
enum L10n {
    static let appName = "一闪"
    static let aboutMenu = "关于一闪"
    static let settings = "设置…"
    static let quit = "退出一闪"
    static let checkForUpdates = "检查更新…"
    static let updates = "更新"
    static let updatesHelp = "向 GitHub Releases 查询新版本。这一步只下载更新说明和安装包，不上传剪贴板、截图或搜索记录。"

    static let openLauncher = "打开启动器"
    static let openClipboard = "剪贴板历史"
    static let openCapture = "区域截图"
    static let launcher = "启动器"
    static let clipboard = "剪贴板"
    static let capture = "区域截图"
    static let overflow = "菜单栏溢出"
    static let overflowNative = "空间不足时，点按系统菜单栏上的双箭头展开隐藏的图标。再点一次即可收起。"
    static let overflowDismissal = "点按菜单栏外或按 Esc 时收起"
    static let overflowHelp = "需要「辅助功能」权限。一闪只在能识别系统双箭头时协助收起。若菜单已打开，先关闭菜单。"
    static let inlineOverflow = "在菜单栏同一行展开隐藏图标（实验功能）"
    static let inlineOverflowExpand = "展开隐藏图标"
    static let inlineOverflowCollapse = "收起隐藏图标"
    static let inlineOverflowMoveZap = "若一闪已隐藏，请先临时隐藏几个其他菜单栏图标。按住 ⌘ 将一闪的原图标拖到灰色项目右侧。展开区内无法拖动。"
    static let inlineOverflowActivateDisplay = "请先点一下此屏幕上的应用窗口，再展开菜单栏。"
    static let inlineOverflowUnavailable = "当前菜单栏布局无法定位灰色图标的原生菜单。"
    static let inlineOverflowHelp = "空间不足时，点按双箭头查看隐藏状态项的实时画面。请将一闪图标放在要展开的图标右侧，按住 ⌘ 可拖动调整。无法确认原控件位置时会跳过点按。"
    static let inlineOverflowPermissions = "一闪需要「屏幕录制」来显示图标，并通过「辅助功能」将点按交给原应用。"
    static let grantOverflowAccessibility = "授权辅助功能"
    static let grantOverflowRecording = "授权屏幕录制"

    static let searchApps = "搜索应用"
    static let searchClipboard = "搜索剪贴板历史"
    static let indexingApps = "正在读取本机应用…"
    static let noAppMatch = "没有匹配的应用"
    static let noClipMatch = "没有匹配的记录"
    static let clipboardEmpty = "还没有复制内容"
    static let clipboardEmptyHint = "复制文本或图片后，会按时间出现在这里。"
    static let imageLabel = "图片"
    static let imagePreview = "图片预览"
    static let imagePreviewUnavailable = "无法预览这张图片"
    static let systemLocation = "系统"
    static let applicationsLocation = "应用程序"

    static let choose = "选择"
    static let open = "打开"
    static let paste = "粘贴"
    static let close = "关闭"
    static let pin = "置顶"
    static let unpin = "取消置顶"
    static let selectAll = "全选"
    static let multiSelect = "多选"
    static let cancelSelection = "取消多选"
    static let pasteInOrder = "按顺序粘贴"
    static func selectedCount(_ count: Int) -> String { "已选 \(count) 条" }
    static func deleteSelection(_ count: Int) -> String { "删除所选（\(count)）" }
    static let deleteItem = "删除这条"

    static let accessibilityGranted = "辅助功能：已授权"
    static let accessibilityMissing = "辅助功能：未授权…"
    static let screenRecordingGranted = "屏幕录制：已授权"
    static let screenRecordingMissing = "屏幕录制：未授权…"
    static let screenRecordingTitle = "屏幕录制"
    static let screenRecordingBody = "区域截图需要「屏幕录制」权限。系统会把一闪加进列表，你再打开开关。截到的是按下快捷键那一刻的画面。"
    static let screenRecordingPath = "系统设置 → 隐私与安全性 → 屏幕录制 → 打开「一闪」或 Zap"
    static let screenRecordingRestart = "如果刚刚打开了权限却仍截不到画面，退出并重新打开一闪。"
    static let accessibilityTitle = "辅助功能"
    static let accessibilityBody = "自动粘贴和跨应用划词翻译需要「辅助功能」权限。只有按下翻译快捷键时，一闪才读取当前选区。未授权时，选中一条记录仍会放回系统剪贴板，再用 ⌘V 粘贴即可。启动器不依赖这项权限。"
    static let accessibilityBanner = "还没有辅助功能权限。选中后请按 ⌘V 粘贴。"
    static let accessibilityRestart = "如果刚刚打开了权限却仍不能自动粘贴，退出并重新打开一闪。"
    static let accessibilityPath = "系统设置 → 隐私与安全性 → 辅助功能 → 打开「一闪」或 Zap"
    static let grantAccess = "去授权"
    static let openSystemSettings = "打开系统设置"

    static let hotkeys = "快捷键"
    static let hotkeyHelp = "点按按键框，再按下新的组合。至少要有一个修饰键。Esc 取消。"
    static let recording = "请按下快捷键…"
    static let restoreDefaults = "恢复默认快捷键"
    static let defaultHotkeys = "默认是 ⌥Space 打开启动器，⌥⇧Space 打开剪贴板历史，⌥⇧S 区域截图。"
    static let hotkeyConflict = "这个快捷键已经用于另一项功能"
    static let hotkeyRejected = "系统没有接受这个快捷键，它可能已被占用"

    static let clipboardSection = "剪贴板"
    static let diskUsage = "磁盘占用"
    static let clipboardLimit = "最多保留 200 条，磁盘占用不超过 256 MB，两项同时生效。放不下时会先删掉最早、且没有置顶的记录。置顶会计入条数和占用，但不会被自动删除。可以只删除一条。超过约 20 万字的文本，以及大于 8 MB 的图片不会记入。标记为密码或临时内容的剪贴板会被跳过。"
    static let pinnedOverDisk = "置顶内容已超过磁盘预算，不会自动删除。"
    static let pinnedOverCount = "置顶内容已超过条数上限，不会自动删除。"
    static let pinnedOverDiskAndCount = "置顶内容已超过磁盘预算和条数上限，不会自动删除。"

    static func clipboardLimitWarning(_ warning: ClipboardLimitWarning) -> String {
        switch warning {
        case .pinnedOverDisk:
            return pinnedOverDisk
        case .pinnedOverCount:
            return pinnedOverCount
        case .pinnedOverDiskAndCount:
            return pinnedOverDiskAndCount
        }
    }

    static let clearHistory = "清空历史"
    static let clearTitle = "清空剪贴板历史？"
    static let clearMessage = "本机保存的文本和图片记录会被删除。此操作无法撤销。"
    static let clearConfirm = "清空"
    static let cancel = "取消"

    static let aboutIntro = "一闪住在菜单栏里，用快捷键唤起这三件事。"
    static let aboutLauncher = "启动器：搜索并打开本机应用，允许漏字和少量错字。"
    static let aboutClipboard = "剪贴板历史：浏览、搜索复制过的文本和图片，并粘贴到当前最前面的应用。"
    static let aboutCapture = "区域截图：框选画面，画箭头、方框、铅笔、记号笔、马赛克和文字，然后复制、保存，或置顶成贴图。"
    static let aboutPrivacy = "剪贴板、截图和搜索都留在这台 Mac 上，不会上传。"
    static let aboutCopyright = "© 2026 Benny · MIT"
    static let github = "GitHub"
    static let githubURL = "https://github.com/Aniu456/Zap"

    static let toolArrow = "箭头"
    static let toolBox = "方框"
    static let toolText = "文字"
    static let toolMosaic = "马赛克"
    static let toolPencil = "铅笔"
    static let toolMarker = "记号笔"
    static let toolEraser = "橡皮擦"
    static let undo = "撤销"
    static let redo = "重做"
    static let copyCapture = "复制"
    static let pinCapture = "置顶"
    static let saveCapture = "保存"
    static let closePin = "关闭"
    static let captureSelectHint = "拖拽选择区域，Esc 取消"
    static let captureEditHint = "⌘Z 撤销   ⌘⇧Z 重做   ⌘S 保存   ↩ 复制   ⌘P 置顶   Esc 取消"
    static let captureCaption = "截图"
}
