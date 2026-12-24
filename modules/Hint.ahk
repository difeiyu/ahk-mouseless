; ============================================================
; modules/Hint.ahk —— Hint navigation
;
; Providers are interchangeable and share one candidate contract:
;   [{x, y, el}]
; UIA keeps its element object; Segment sets el=0.
;
; Hint owns the state machine, stable tag assignment, input matching,
; overlay rendering and mode transitions. Providers only collect points.
; ============================================================

class Hint {
    static Binds := 0
    static Labels := []
    static Typed := ""
    static Overlay := 0
    static Controls := []
    static Grid := 0
    static Gen := 0
    static Chars := "abcdefghijklmnopqrstuvwxyz;"
    static Origin := "base"
    static ProviderUsed := ""

    static Declare() {
        if !Config.Bool("Hint", "Enabled", 1)
            return

        Modes.Allow("hint")
        Modes.Solo("hint")
        Modes.Keep("hint", false)
        Modes.OnLeave("hint", (*) => Hint.Leave())
        Modes.Add("hint", "leave", (*) => Hint.Cleanup())

        entryMode := StrLower(Config.Get("Hint", "EntryMode", "mouse"))
        if !InList(["base", "mouse"], entryMode)
            entryMode := "mouse"

        ; Mouse is modal. Register this one action as an explicit modal exception;
        ; do not weaken the global modal policy for the rest of the module.
        if (entryMode = "mouse" && !InList(KB.AlwaysOnIds, "hint.enter"))
            KB.AlwaysOnIds.Push("hint.enter")

        table := {
            enter: {key: Config.Get("Hint", "Key", "^]"), desc: "Hint：打标签跳转",
                    mode: entryMode, fn: (*) => Hint.Enter()},
            leave: {key: "Esc", desc: "Hint：退出", fn: (*) => Hint.Leave()},
            grid1: {key: "1", desc: "网格：选格", fn: (*) => Hint.GridPick(1)},
            grid2: {key: "2", desc: "网格：选格", fn: (*) => Hint.GridPick(2)},
            grid3: {key: "3", desc: "网格：选格", fn: (*) => Hint.GridPick(3)},
            grid4: {key: "4", desc: "网格：选格", fn: (*) => Hint.GridPick(4)},
            grid5: {key: "5", desc: "网格：选格", fn: (*) => Hint.GridPick(5)},
            grid6: {key: "6", desc: "网格：选格", fn: (*) => Hint.GridPick(6)},
            grid7: {key: "7", desc: "网格：选格", fn: (*) => Hint.GridPick(7)},
            grid8: {key: "8", desc: "网格：选格", fn: (*) => Hint.GridPick(8)},
            grid9: {key: "9", desc: "网格：选格", fn: (*) => Hint.GridPick(9)}
        }
        for c in StrSplit(Hint.Chars)
            table.%("k_" c)% := {key: c, desc: "Hint 标签字符 " c, fn: Hint.MakeTyper(c)}

        Hint.Binds := KB.Bind("hint", {mode: "hint"}, table)
    }

    static MakeTyper(c) => (*) => Hint.Type(c)

    ; ---------- Mode lifecycle ----------
    static Enter(*) {
        entryMode := StrLower(Config.Get("Hint", "EntryMode", "mouse"))
        if !InList(["base", "mouse"], entryMode)
            entryMode := "mouse"
        if (Modes.Current != entryMode)
            return

        Hint.Origin := Modes.Current
        ; Mouse.Leave performs the full shutdown: timer, KeyGuard, held buttons,
        ; movement model and cursor indicator. Hint must not bypass that lifecycle.
        if (Hint.Origin = "mouse")
            Mouse.Leave()

        Modes.Enter("hint")
        Hint.Typed := ""
        Hint.Labels := []
        Hint.Grid := 0
        Hint.ProviderUsed := ""

        if !Hint.Collect()
            Hint.GridStart()

        Hint.Draw()
        Util.Log("进入 Hint：" Hint.ProviderUsed "，候选 " Hint.Labels.Length
            . (Hint.Grid ? "（网格退化）" : ""))
    }

    ; Esc restores the entry mode. Focus exit is handled by Modes.OnFocus and
    ; must not start Mouse in the newly focused window.
    static Leave(*) {
        if (Modes.Current != "hint")
            return
        origin := Hint.Origin
        reason := Modes.Reason
        Modes.Leave(reason)
        if (reason != "focus" && origin = "mouse")
            Mouse.Enter()
    }

    ; A successful target selection always returns to mouse mode for click actions.
    static LeaveToMouse() {
        if (Modes.Current != "hint")
            return
        Modes.Leave()
        Mouse.Enter()
    }

    ; ---------- Provider orchestration ----------
    static Collect() {
        hwnd := WinExist("A")
        if !hwnd
            return false

        primary := StrLower(Config.Get("Hint", "Provider", "UIA"))
        if !InList(["uia", "segment"], primary)
            primary := "uia"

        items := Hint.CollectFrom(primary, hwnd)
        used := primary

        fallback := StrLower(Config.Get("Hint", "Fallback", "other"))
        if (!items.Length && fallback = "other") {
            alternate := (primary = "uia") ? "segment" : "uia"
            items := Hint.CollectFrom(alternate, hwnd)
            if items.Length
                used := alternate
        }

        if !items.Length
            return false

        ; Vision providers segment the captured bitmap, so anything that is not the
        ; target window (a leftover overlay, the taskbar, a fallback screen copy) can
        ; leak in as a candidate. Keep only points that fall inside the window.
        if Config.Bool("Hint", "ClipToWindow", 1)
            items := Hint.ClipToWindow(items, hwnd)

        Hint.Labels := Hint.Normalize(items)
        if !Hint.Labels.Length
            return false

        Hint.ProviderUsed := StrUpper(used)
        Hint.AssignTags()
        return true
    }

    static CollectFrom(provider, hwnd) {
        try {
            items := HintProviders.Collect(provider, hwnd)
            Util.Log("Hint Provider " StrUpper(provider) "：" items.Length " 个候选")
            return items
        } catch as e {
            Util.Log("Hint Provider " StrUpper(provider) " 失败：" e.Message)
            return []
        }
    }

    static ClipToWindow(items, hwnd) {
        try WinGetPos(&wx, &wy, &ww, &wh, "ahk_id " hwnd)
        catch
            return items
        if (ww <= 0 || wh <= 0)
            return items
        out := []
        for item in items {
            if (item.x >= wx - 2 && item.x <= wx + ww + 2
                && item.y >= wy - 2 && item.y <= wy + wh + 2)
                out.Push(item)
        }
        if (out.Length < items.Length)
            Util.Log("Hint 剪裁：窗口外候选 " (items.Length - out.Length) " 个已丢弃")
        return out
    }

    ; Deduplicate identical centers, sort top-to-bottom / left-to-right, then cap.
    ; Sorting here makes tags independent of UIA tree order or Rust traversal order.
    static Normalize(items) {
        seen := Map()
        out := []
        ; Thin slivers are frame edges, not targets: a 3x18 strip is never something
        ; the user wants to click, and it doubles the pill count on dense UIs.
        minSide := Max(1, Config.Num("Hint", "MinSide", 8))
        for item in items {
            if (!IsNumber(item.x) || !IsNumber(item.y))
                continue
            if (item.HasOwnProp("w") && item.HasOwnProp("h") && Min(item.w, item.h) < minSide)
                continue
            key := item.x "," item.y
            if seen.Has(key)
                continue
            seen[key] := 1
            out.Push(item)
        }

        if (out.Length > 1)
            Hint.SortByPosition(out, 1, out.Length)

        cap := Max(1, Config.Num("Hint", "MaxTargets", 1200))
        if (out.Length > cap) {
            out.Length := cap
            Util.Log("Hint 候选超过 MaxTargets，按屏幕位置保留前 " cap " 个")
        }
        return out
    }

    static Before(a, b) => (a.y < b.y) || (a.y = b.y && a.x < b.x)

    static SortByPosition(items, lo, hi) {
        i := lo, j := hi
        pivot := items[(lo + hi) // 2]
        while (i <= j) {
            while (Hint.Before(items[i], pivot))
                i++
            while (Hint.Before(pivot, items[j]))
                j--
            if (i <= j) {
                tmp := items[i]
                items[i] := items[j]
                items[j] := tmp
                i++, j--
            }
        }
        if (lo < j)
            Hint.SortByPosition(items, lo, j)
        if (i < hi)
            Hint.SortByPosition(items, i, hi)
    }

    ; All labels have the same length. Extend the radix when needed rather than
    ; silently dropping candidates at the old 27^2 ceiling.
    static AssignTags() {
        cs := StrSplit(Hint.Chars)
        radix := cs.Length
        count := Hint.Labels.Length
        tagLen := 2
        capacity := radix * radix
        while (capacity < count) {
            tagLen++
            capacity *= radix
        }

        for i, item in Hint.Labels {
            n := i - 1
            tag := ""
            loop tagLen {
                digit := Mod(n, radix)
                tag := cs[digit + 1] tag
                n := Floor(n / radix)
            }
            item.tag := tag
        }
    }

    ; ---------- Grid fallback ----------
    static GridStart() {
        try {
            WinGetClientPos(&x, &y, &w, &h, "A")
        } catch {
            x := DllCall("GetSystemMetrics", "Int", 76, "Int")
            y := DllCall("GetSystemMetrics", "Int", 77, "Int")
            w := DllCall("GetSystemMetrics", "Int", 78, "Int")
            h := DllCall("GetSystemMetrics", "Int", 79, "Int")
        }
        if (w < 8 || h < 8)
            x := 0, y := 0, w := A_ScreenWidth, h := A_ScreenHeight

        Hint.Grid := {x: x, y: y, w: w, h: h, depth: 0}
        Hint.Labels := []
        loop 9 {
            gx := x + Mod(A_Index - 1, 3) * w // 3
            gy := y + Floor((A_Index - 1) / 3) * h // 3
            Hint.Labels.Push({tag: "" A_Index, x: gx + w // 6, y: gy + h // 6, el: 0})
        }
        Util.Tip("Hint：识别不可用，使用 3×3 网格 / Esc 退出", 2000)
    }

    static GridPick(n) {
        if !Hint.Grid
            return
        g := Hint.Grid
        g.x += Mod(n - 1, 3) * g.w // 3
        g.y += Floor((n - 1) / 3) * g.h // 3
        g.w //= 3, g.h //= 3, g.depth++
        if (g.depth >= 3 || g.w < 24 || g.h < 24) {
            Hint.Jump(g.x + g.w // 2, g.y + g.h // 2, 0)
            return
        }
        Hint.GridStart2(g)
    }

    static GridStart2(g) {
        Hint.Labels := []
        loop 9 {
            gx := g.x + Mod(A_Index - 1, 3) * g.w // 3
            gy := g.y + Floor((A_Index - 1) / 3) * g.h // 3
            Hint.Labels.Push({tag: "" A_Index, x: gx + g.w // 6, y: gy + g.h // 6, el: 0})
        }
        Hint.Draw()
    }

    ; ---------- Prefix input ----------
    static Type(c) {
        Critical
        if Hint.Grid
            return

        Hint.Typed .= c
        match := []
        for item in Hint.Labels {
            if (SubStr(item.tag, 1, StrLen(Hint.Typed)) = Hint.Typed)
                match.Push(item)
        }

        if !match.Length {
            SoundBeep(600, 80)
            Hint.Leave()
            return
        }
        if (match.Length = 1) {
            Hint.Jump(match[1].x, match[1].y, match[1].el)
            return
        }
        Hint.Filter(Hint.Typed)
    }

    ; ---------- Jump ----------
    static Jump(x, y, el := 0) {
        DllCall("SetCursorPos", "Int", x, "Int", y)
        Modes.ClickWindow("mouse")
        Util.Log("Hint 跳到 " x "," y "（" Hint.ProviderUsed "）")
        Hint.LeaveToMouse()
    }

    ; ---------- Single top-level overlay ----------
    ; A single transparent, non-activating top-level GUI contains the visible pills.
    ; This avoids one top-level window per target while retaining normal AHK controls.
    ; Built once per session: filtering only toggles control visibility, so the first
    ; keystroke no longer destroys and re-creates the whole overlay.
    static Draw() {
        Hint.ClearControls()
        Hint.Gen++
        gen := Hint.Gen
        list := Hint.Labels
        if !list.Length
            return

        minX := list[1].x, maxX := list[1].x
        minY := list[1].y, maxY := list[1].y
        for item in list {
            minX := Min(minX, item.x), maxX := Max(maxX, item.x)
            minY := Min(minY, item.y), maxY := Max(maxY, item.y)
        }
        padX := 26, padY := 18
        left := minX - padX, top := minY - padY
        width := Max(1, maxX - minX + padX * 2)
        height := Max(1, maxY - minY + padY * 2)

        if !Hint.Overlay {
            Hint.Overlay := Gui("-Caption +AlwaysOnTop +ToolWindow -DPIScale", "Hint Overlay")
            Hint.Overlay.MarginX := 0
            Hint.Overlay.MarginY := 0
            Hint.Overlay.BackColor := "FF00FF"
            WinSetExStyle("+0x08000000", Hint.Overlay.Hwnd) ; WS_EX_NOACTIVATE
            WinSetExStyle("+0x00000020", Hint.Overlay.Hwnd) ; WS_EX_TRANSPARENT
            WinSetTransColor("FF00FF", Hint.Overlay.Hwnd)
        }

        Hint.Overlay.Show("NA x" left " y" top " w" width " h" height)
        for item in list {
            if (gen != Hint.Gen)
                return
            x := item.x - left - 19
            y := item.y - top - 10
            ctl := Hint.Overlay.Add("Text"
                , "x" x " y" y " w38 h20 Center 0x200 Background252932 cFFBE78"
                , item.tag)
            ctl.SetFont("s9 bold", "Segoe UI")
            try WinSetRegion("0-0 W38 H20 R10-10", "ahk_id " ctl.Hwnd)
            item.ctl := ctl
            Hint.Controls.Push(ctl)
        }
    }

    ; Prefix narrowing keeps the already-rendered pills and only hides the ones
    ; that dropped out, matching the visual model of narrowing a hint set.
    static Filter(prefix) {
        n := StrLen(prefix)
        for item in Hint.Labels {
            if !item.HasProp("ctl")
                continue
            try item.ctl.Visible := (SubStr(item.tag, 1, n) = prefix)
        }
    }

    static ClearControls() {
        for ctl in Hint.Controls
            try ctl.Destroy()
        Hint.Controls := []
    }

    static Cleanup() {
        Hint.Clear()
        Hint.Typed := ""
        Hint.Labels := []
        Hint.Grid := 0
        Hint.ProviderUsed := ""
        Hint.Origin := "base"
    }

    static Clear() {
        Hint.Gen++
        Hint.ClearControls()
        if Hint.Overlay
            try Hint.Overlay.Hide()
    }
}

Modules.Register(Hint)

