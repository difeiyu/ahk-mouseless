; ============================================================
; modules/Desktop.ahk —— 虚拟桌面（依赖 VirtualDesktopAccessor.dll）
; 5 个热键。DLL 缺失时整组不注册并给出提示，
; 而不是等到按键时才抛错。
; ============================================================

class Desktop {
    static Wrap := false
    static AutoCreate := false
    static TipMs := 1500
    static Enabled := false
    static Binds := 0

    static Declare() {
        Desktop.Wrap := Config.Bool("Desktop", "Wrap", 0)
        Desktop.AutoCreate := Config.Bool("Desktop", "AutoCreate", 0)
        Desktop.TipMs := Config.Num("Desktop", "TipMs", 1500)

        if (!VDA.Load()) {
            KB.Warnings.Push("未找到 VirtualDesktopAccessor.dll → 虚拟桌面 5 个快捷键未注册（把 DLL 放到脚本同目录即可）")
            return
        }
        Desktop.Enabled := true

        Desktop.Binds := KB.Bind("desktop", {}, {
            windowToRight: {key: "#!Right", desc: "窗口移到右桌面（人留在原桌面）", fn: (*) => Desktop.Next()},
            windowToLeft:  {key: "#!Left",  desc: "窗口移到左桌面（人留在原桌面）", fn: (*) => Desktop.Prev()},
            moveToRight:   {key: "#+Right", desc: "窗口移到右桌面并跟过去",         fn: (*) => Desktop.NextGo()},
            moveToLeft:    {key: "#+Left",  desc: "窗口移到左桌面并跟过去",         fn: (*) => Desktop.PrevGo()},
            which:         {key: "#!t",     desc: "查看窗口在第几个桌面",           fn: (*) => Desktop.Status()},
        })
    }

    ; ---------- 热键 ----------
    static Next(*)   => Desktop.TryMove(1, false)
    static Prev(*)   => Desktop.TryMove(-1, false)
    static NextGo(*) => Desktop.TryMove(1, true)
    static PrevGo(*) => Desktop.TryMove(-1, true)

    static TryMove(delta, follow) {
        try {
            Desktop.MoveRelative(delta, follow)
        } catch as e {
            Util.Tip("✘ " e.Message, 2500)
        }
    }

    static Status(*) {
        try {
            Util.Tip(Desktop.StatusText(), Desktop.TipMs)
        } catch as e {
            Util.Tip("✘ " e.Message, 2500)
        }
    }

    ; ---------- 核心 ----------
    static MoveRelative(delta, follow) {
        hwnd := Desktop.ActiveTarget()

        cur := Desktop.WinDesktop(hwnd)
        if (cur < 0)
            cur := Desktop.Current()
        cnt := Desktop.Count()
        if (cnt < 1)
            throw Error("读不到桌面数量")

        target := cur + delta
        if (target < 0 || target >= cnt) {
            if (Desktop.Wrap) {
                target := (delta > 0) ? 0 : cnt - 1
            } else if (delta > 0 && Desktop.AutoCreate && VDA.Has("CreateDesktop")) {
                created := Desktop.New()
                if (created < 0)
                    throw Error("已在最右桌面，新建桌面也失败（返回 " created "）")
                target := created
                cnt += 1
            } else {
                throw Error("已经是" ((delta > 0) ? "最右" : "最左") "一个桌面了")
            }
        }

        Desktop.MoveWin(hwnd, target)
        if (follow)
            Desktop.Goto(target)

        Util.Tip("已移到桌面 " (target + 1) "/" cnt, Desktop.TipMs)
        return target
    }

    static StatusText() {
        cnt := Desktop.Count()
        curView := Desktop.Current()
        hwnd := WinExist("A")
        curWin := hwnd ? Desktop.WinDesktop(hwnd) : -1
        title := hwnd ? WinGetTitle(hwnd) : "（无窗口）"
        if (StrLen(title) > 28)
            title := SubStr(title, 1, 28) "…"

        text := "窗口：" title
        text .= "`n窗口在第 " (curWin + 1) " 个桌面，当前看第 " (curView + 1) " 个，共 " cnt " 个"
        if (VDA.Has("GetDesktopName")) {
            name := Desktop.Name(curView)
            if (name != "")
                text .= "`n本桌面名：" name
        }
        return text
    }

    static ActiveTarget() {
        hwnd := WinExist("A")
        if (!hwnd)
            throw Error("没找到目标窗口")
        cls := WinGetClass(hwnd)
        if (cls = "Progman" || cls = "WorkerW")
            throw Error("焦点在桌面本身，先点一个窗口")
        return hwnd
    }

    ; ---------- 薄封装 ----------
    static Count()        => VDA.Call("GetDesktopCount", "Int")
    static Current()      => VDA.Call("GetCurrentDesktopNumber", "Int")
    static WinDesktop(h)  => VDA.Call("GetWindowDesktopNumber", "Ptr", h, "Int")
    static MoveWin(h, n)  => VDA.Call("MoveWindowToDesktopNumber", "Ptr", h, "Int", n, "Int")
    static Goto(n)        => VDA.Call("GoToDesktopNumber", "Int", n, "Int")
    static New()          => VDA.Call("CreateDesktop", "Int")

    static Name(n) {
        buf := Buffer(1024, 0)
        rc := VDA.Call("GetDesktopName", "Int", n, "Ptr", buf, "Ptr", buf.Size, "Int")
        return (rc = 0) ? StrGet(buf, 1024, "UTF-8") : ""
    }
}

; ============================================================
class VDA {
    static hLib := 0
    static dllPath := ""
    static fn := Map()

    static Candidates() {
        list := [
            A_ScriptDir "\VirtualDesktopAccessor.dll",
            A_ScriptDir "\target\debug\VirtualDesktopAccessor.dll",
            A_ScriptDir "\target\release\VirtualDesktopAccessor.dll",
        ]
        la := EnvGet("LOCALAPPDATA")
        if (la != "")
            list.Push(la "\VirtualDesktopAccessor\VirtualDesktopAccessor.dll")
        return list
    }

    static Load() {
        if (this.hLib)
            return true
        for p in this.Candidates() {
            if !FileExist(p)
                continue
            h := DllCall("LoadLibraryW", "Str", p, "Ptr")
            if (h) {
                this.hLib := h
                this.dllPath := p
                return true
            }
        }
        return false
    }

    static Proc(name) {
        if (!this.Load())
            throw Error("没找到 VirtualDesktopAccessor.dll（放在脚本同目录）")
        if (this.fn.Has(name))
            return this.fn[name]
        p := DllCall("GetProcAddress", "Ptr", this.hLib, "AStr", name, "Ptr")
        if (!p)
            throw Error("DLL 没有导出 " name "（DLL 太旧或 32/64 位不匹配）")
        this.fn[name] := p
        return p
    }

    static Call(name, params*) => DllCall(this.Proc(name), params*)

    static Has(name) {
        try {
            this.Proc(name)
            return true
        } catch {
            return false
        }
    }
}
; v1.7.0：自注册（Core 不再手写 Declare 清单）
Modules.Register(Desktop)
