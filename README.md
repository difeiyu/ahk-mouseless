# ahk-mouseless

**一副键盘操作整个 Windows：光标、滚轮、搬窗口、Vim 式编辑，而且每个窗口记得自己上次的模式。**

![demo](docs/demo.gif)

---

## 鼠标参与 / 无鼠标

同一个动作，少了两次"手离开键盘"：

| 场景 | 以前 | 现在 |
|---|---|---|
| 在文件夹里找一个文件 | 手离开键盘 → 摸鼠标 → 双击 → 手回键盘 | `jjj` 定位，`l` 打开 |
| 改一句话里的三个字 | 摸鼠标点三次，再摸回键盘 | `Ctrl+[` → `w` `x` `p` |
| 把窗口从这块屏挪到那块 | 拖标题栏，或者 `Win`+方向键按半天 | `Alt+Space` → `p` → `wasd` → `p` |

```
以前：  键盘 ──伸手──▶ 鼠标 ──伸手──▶ 键盘 ──伸手──▶ 鼠标 ……
现在：  键盘 ──(同一个模式内)──▶ 键盘
```

---

## 五个场景

| 场景 | 痛点 | 按键 | 结果 |
|---|---|---|---|
| **鼠标键模式** | 只想点一下"确定"，手却要离开键盘 | `Alt+Space` 进 → `wasd` 移 · `kjhl` 滚 · `i`/`o` 左右键 · `Space` 按住 · `p` 抓窗口 · `Shift` 慢速 · `Esc`/`End` 退 | 光标、滚轮、拖拽全在键盘上；按住 `Ctrl`/`Win` 时暂停位移，组合键照常给系统 |
| **normal 模式** | Vim 肌肉记忆在记事本、浏览器里全废 | `Ctrl+[` 进 → `hjkl` `w e b` `0 $` `x X s S` `gg G` `dd dw` `y` `p` `u` `Ctrl+r`；`i a I A o O C` 编辑完自动回主模式 | 任何有标准编辑控件的地方都是 Vim；顶部绿条提示当前在 normal |
| **visual 模式** | 选一段字要按住 Shift 敲方向键 | normal 里 `v`（按字符）/ `V`（按整行）→ `hjkl` `w e b` 扩选 → `y` 复制 / `x` 剪切 | 顶部转为紫条，选完自动回 normal |
| **全局 `LWin` 导航** | 想移光标，但不想先"进模式" | `LWin+hjkl` 移 · `LWin+y/o` 行首尾 · `LWin+Ctrl+h/l` 按词 · `LWin+Shift+hjkl` 选择 | 不进任何模式，任何应用里都能用，零记忆负担 |
| **托盘溢出窗导览** | 藏在 `^` 里的图标只能一个个点开看 | `LWin+B` 进 → `hjkl` 导览 · `i` 打开（光标居中）· `o` 右键菜单 · `Esc` 收起（光标居中） | 自动补发 `Enter` 把溢出窗真的弹出来；`Esc` 先关菜单再收窗，光标移开托盘才收起 |


完整键位以源码为准，见 [键位表](docs/keys.md)。

---

## 为什么不像"又一个 AHK 脚本"

**1. 以「窗口」为操作单位：身份令牌贯穿全项目。**
每个窗口都有一份身份 `{hwnd, pid, name, path, class, title, root}`，规则串可以写到 `exe:explorer.exe&class:CabinetWClass&title:*项目*`，并且这个规则同时用于：热键作用域、模式记忆、窗口位置持久化、事件过滤、模块配置。

**2. 按窗口、按模式隔离按键。**
键位不是全局的一张表，而是 `键 × 模式 × 窗口规则` 的三维注册：资源管理器里的 `j` 是"下一项"，normal 里的 `j` 是"下移一行"，两者互不干扰。没绑的裸键在当前模式里会被吞掉（不会漏进前台文档）；同键同模式同作用域重复声明会在**启动时直接报错**，而不是静默覆盖。

**3. 窗口事件驱动，没有轮询。**
`SetWinEventHook` 推 `focus / create / destroy / show / hide / minimize / restore / objectfocus`，有事件当场派发。所以"切窗口退模式、切回来恢复模式"是事件，不是定时器；实测"事件 → 派发"`0ms`，退出旧模式 15~16ms、恢复新模式 31~32ms（一个 AHK 调度节拍 ≈15.6ms）。

**4. 键位/配置/代码三层分离。**
`modules\*.ahk` 里只有声明表与动作函数，键名由 `config\keys.ini`（或设置台）覆盖，行为开关在 `config\config.ini`。想换手感不必改代码；想停用某个模块是 `[Modules] 模块名=0`。

---

## 三个"顺手解决一个痛点"的例子


**① 只对"某个目录的资源管理器窗口"下键 —— 身份令牌 + 作用域**

三个资源管理器窗口长得一模一样，但你只想在项目目录那个里用 `j/k`。

```ahk
class ProjWin {
    static Rule := "exe:explorer.exe&class:CabinetWClass&title:*ahk-mouseless*"

    static Declare() {
        KB.Bind("projwin", {}, {
            jump: {key: "^!j", desc: "跳到项目目录窗口（唯一命中）", fn: (*) => ProjWin.Jump()}
        })
    }

    static Jump() {
        id := AppMatcher.First(ProjWin.Rule)        ; 拿规则反查窗口：{hwnd,title,class,name,path,…} 或 0
        if !id
            return Util.Tip("✘ 没有窗口匹配 " ProjWin.Rule)
        WinActivate("ahk_id " id["hwnd"])
        Util.Tip("→ " id["title"])
    }
}
Modules.Register(ProjWin)
```

要点：`AppMatcher.First` 是"规则 → 窗口"的反查，不需要自己写 `WinGetList` 循环；同一个规则串也能直接喂给 `KB.Bind` 的 `app:` 字段和 `Events.Bind` 的过滤器。

**② 某个应用一出现就接管，关掉就自动退出 —— 事件 + 自定义模式**

痛点：看长图/看 PDF 时想用 `j/k` 滚，但为此常驻一个模式会污染所有窗口。

```ahk
class PeekPad {
    static Declare() {
        Modes.Allow("peek")            ; 登记自定义模式（幂等）
        Modes.Keep("peek", false)      ; 不参与"按窗口记忆"，切窗口就退
        KB.Bind("peek", {}, {
            down: {key: "j", desc: "peek：下滚", mode: "peek", fn: (*) => Send("{WheelDown}")},
            up:   {key: "k", desc: "peek：上滚", mode: "peek", fn: (*) => Send("{WheelUp}")},
            exit: {key: "Esc", desc: "peek：关闭", mode: "peek", fn: (*) => Send("{Esc}")}
        })
        ; 窗口出现 → 进模式；窗口销毁 → 退模式（一次性控制，不需要轮询）
        Events.Bind("create",  "exe:PowerToys.Peek.UI.exe", (*) => Modes.To("peek", "peek-create"))
        Events.Bind("destroy", "exe:PowerToys.Peek.UI.exe", (*) => Modes.Is("peek") && Modes.Leave())
    }
}
Modules.Register(PeekPad)
```

要点：`Events.Bind` 的过滤器语法和匹配规则同一套；`Modes.To` 是唯一允许的切模式入口

**③ 下班收摊：把一类窗口全部找出来归位 —— 身份反查 + 窗口状态持久化**

痛点：每天收工前把十个窗口一个个最小化/摆回原位。

```ahk
class WrapUp {
    static Rule := "exe:Code.exe"

    static Declare() {
        KB.Bind("wrapup", {}, {
            go: {key: "<#+w", desc: "把 VS Code 的所有窗口归位并最小化", fn: (*) => WrapUp.Go()}
        })
    }

    static Go() {
        wins := AppMatcher.Windows(WrapUp.Rule, Map("visible", 1))   ; 规则 → 全部窗口（只留可见顶层）
        for id in wins {
            WinState.Snapshot(id["hwnd"])      ; 记下位置/大小/最大化 + 当前模式
            WinMinimize("ahk_id " id["hwnd"])
        }
        Util.Tip("收摊 " wins.Length " 个窗口")
    }
}
Modules.Register(WrapUp)
```

要点：`AppMatcher.Windows` 返回与 `WindowIdentity.Of` 同形状的数组，直接喂给 `WinState` / `WinRestore` / `Events`；"一个进程多个窗口"在这里是常态而不是特例。

---

## 安装

```text
1) 装 AutoHotkey v2
2) 取得本仓库，保持目录结构不变
3) 双击 AutoHotkey64.ahk
```

目录约定：

| 目录 | 内容 |
|---|---|
| `config\` | 用户配置与状态 ini（`config.ini` / `keys.ini` / `stats.ini` …） |
| `bin\` | 编译产物 DLL（`acc_model.dll` / `segment.dll` / `VirtualDesktopAccessor.dll`） |
| `assets\` | 光标与插入符皮肤（`cursors\` `carets\`） |
| `vendor\` | 第三方 AHK 库（`UIA.ahk` / `JSON.ahk`） |
| `lib\` / `modules\` | 内核基础设施 / 功能模块 |
| `native\` | 两个相互隔离的 Rust crate 源码（`acc-model\` `segment\`），产物落到 `bin\` |
| `logs\` / `data\` | 运行期调试 trace / 用户数据 |

---


*把 Windows 上的 手离键盘的时间 压到接近零*


