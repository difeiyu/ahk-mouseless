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
    static Hwnd := 0
    static Alpha := 232
    static PillH := 22
    static BorderW := 1
    static FadeMs := 300
    static Fading := false
    static FadeStart := 0
    static FadeTimer := 0
    static FadeError := {Count: 0, Message: "", LoggedAt: 0, Interval: 5000}
    static TextWidthCache := Map()
    static NativeActive := false
    static NativeFailed := false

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
        OnExit(ObjBindMethod(Hint, "OnExit"))
    }

    static OnExit(*) {
        Util.GuardCall(Util.ExitError, "Hint 退出停止淡出失败"
                     , (*) => Hint.CancelFade(false))
        Util.GuardCall(Util.ExitError, "Hint 退出隐藏原生层失败"
                     , (*) => Hint.HideNative())
        Util.GuardCall(Util.ExitError, "Hint 退出销毁覆盖层失败"
                     , (*) => Hint.DestroyOverlay())
        Hint.Controls := []
        return 0
    }

    static DestroyOverlay() {
        ; 未进入 Hint 时 Overlay 保持初始整数 0；不能对它调 Gui.Destroy。
        if (IsObject(Hint.Overlay))
            Hint.Overlay.Destroy()
        Hint.Overlay := 0
    }

    static MakeTyper(c) => (*) => Hint.Type(c)

    ; ---------- Mode lifecycle ----------
    static Enter(*) {
        entryMode := StrLower(Config.Get("Hint", "EntryMode", "mouse"))
        if !InList(["base", "mouse"], entryMode)
            entryMode := "mouse"
        if (Modes.Current != entryMode)
            return
        if (!Modes.CanEnter("hint")) {
            Util.LogInfo("当前窗口已禁用 hint 模式，跳过进入")
            return
        }

        ; 上一会话可能因焦点事件延迟、Provider 异常或确认淡出尚未结束而仍有浮层。
        ; 新会话采集前先让旧胶囊消失，避免跨窗口残留被画进新窗口包围盒。
        Hint.CancelFade(true)
        Hint.Clear()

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
        Hint.Hwnd := 0
        Hint.NativeActive := false
        Hint.NativeFailed := false

        if !Hint.Collect()
            Hint.GridStart()

        Hint.Draw()
        Util.LogInfo("进入 Hint：" Hint.ProviderUsed "，候选 " Hint.Labels.Length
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
        Hint.Hwnd := hwnd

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
            Util.LogDebug("Hint Provider " StrUpper(provider) "：" items.Length " 个候选")
            return items
        } catch as e {
            Util.LogWarn("Hint Provider " StrUpper(provider) " 失败：" e.Message)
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
            Util.LogDebug("Hint 剪裁：窗口外候选 " (items.Length - out.Length) " 个已丢弃")
        return out
    }

    ; Deduplicate identical centers, merge near-overlapping parent/child duplicates,
    ; sort top-to-bottom / left-to-right, then cap.
    ; Sorting here makes tags independent of UIA tree order or Rust traversal order.
    static Normalize(items) {
        minSide := Max(1, Config.Num("Hint", "MinSide", 8))
        seen := Map()
        out := []
        ; Thin slivers are frame edges, not targets: a 3x18 strip is never something
        ; the user wants to click, and it doubles the pill count on dense UIs.
        for item in items {
            if (!IsNumber(item.x) || !IsNumber(item.y))
                continue
            hasRect := item.HasOwnProp("w") && item.HasOwnProp("h")
                && IsNumber(item.w) && IsNumber(item.h) && item.w > 0 && item.h > 0
            if (hasRect && Min(item.w, item.h) < minSide)
                continue

            key := item.x "," item.y

            if (!hasRect) {
                if seen.Has(key)
                    continue
                seen[key] := 1
                out.Push(item)
                continue
            }

            ; Convert the center/size back to a rectangle for overlap comparison.
            L := item.x - item.w // 2
            T := item.y - item.h // 2
            R := L + item.w
            B := T + item.h

            dup := false
            for k, kept in out {
                if (!kept.HasOwnProp("w") || !kept.HasOwnProp("h"))
                    continue
                kL := kept.x - kept.w // 2
                kT := kept.y - kept.h // 2
                kR := kL + kept.w
                kB := kT + kept.h
                ix := Max(0, Min(R, kR) - Max(L, kL))
                iy := Max(0, Min(B, kB) - Max(T, kT))
                if (ix * iy <= 0)
                    continue
                small := Min(item.w * item.h, kept.w * kept.h)
                ; High overlap only; side-by-side controls share an edge but barely
                ; overlap, so the ratio gate protects siblings.
                if (ix * iy / small < 0.5)
                    continue
                sameCenter := (kept.x = item.x && kept.y = item.y)
                cInK := (item.x >= kL && item.x <= kR && item.y >= kT && item.y <= kB)
                kInC := (kept.x >= L && kept.x <= R && kept.y >= T && kept.y <= B)
                if (!sameCenter && !cInK && !kInC)
                    continue
                ; Parent/ancestor and descendant are both enumerated and overlap.
                ; Keep the inner (smaller) target; drop the surrounding wrapper.
                if (item.w * item.h < kept.w * kept.h)
                    out[k] := item
                dup := true
                break
            }
            if (!dup) {
                if (!seen.Has(key))
                    seen[key] := 1
                out.Push(item)
            }
        }

        if (out.Length > 1)
            Hint.SortByPosition(out, 1, out.Length)

        cap := Max(1, Config.Num("Hint", "MaxTargets", 1200))
        if (out.Length > cap) {
            out.Length := cap
            Util.LogWarn("Hint 候选超过 MaxTargets，按屏幕位置保留前 " cap " 个")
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

    ; ---------- Hint 徽章样式 ----------
    ; 四种可选：classic（现有）/ gold（金黄实心）/ neon（紫霓虹描边）/ outline（黑底彩色描边）。
    ; 描边样式用一层略大的底色胶囊做 rim，内层叠底色胶囊。
    static StyleSpec(name) {
        switch name {
            case "gold":
                return {bg: "F5C518", fg: "211A00", done: "9B7A12"
                      , edge: "FFE680", rim: 1, border: 1, palette: []}
            case "neon":
                return {bg: "171027", fg: "E6DCFF", done: "806FAE"
                      , edge: "C77DFF", rim: 1, border: 1
                      , palette: ["C77DFF", "E0AAFF", "9D4EDD", "F15BB5"]}
            case "outline":
                return {bg: "0B0D12", fg: "", done: "687386"
                      , edge: "FF8C42", rim: 1, border: 1
                      , palette: ["FF8C42", "7ED957", "FF5C5C", "4DD0E1", "B388FF", "FFB627"]}
            default:
                return {bg: "20242D", fg: "FFBE78", done: "8A7654"
                      , edge: "59647A", rim: 1, border: 1, palette: []}
        }
    }

    static PrefixMatch(tag, prefix) => SubStr(tag, 1, StrLen(prefix)) = prefix

    static PrefixParts(tag, prefix) {
        n := StrLen(prefix)
        if (n <= 0)
            return {done: "", rest: tag}
        if (n >= StrLen(tag))
            return {done: tag, rest: ""}
        return {done: SubStr(tag, 1, n), rest: SubStr(tag, n + 1)}
    }

    static PillWidth(tag) {
        len := Max(1, StrLen(tag))
        return Max(34, 14 + len * 9)
    }

    static TextWidth(text) {
        if (text = "")
            return 0
        if (Hint.TextWidthCache.Has(text))
            return Hint.TextWidthCache[text]

        hdc := DllCall("GetDC", "Ptr", 0, "Ptr")
        font := DllCall("CreateFontW", "Int", -12, "Int", 0, "Int", 0, "Int", 0
                      , "Int", 700, "UInt", 0, "UInt", 0, "UInt", 0, "UInt", 1
                      , "UInt", 0, "UInt", 0, "UInt", 5, "UInt", 0, "WStr", "Segoe UI")
        old := DllCall("SelectObject", "Ptr", hdc, "Ptr", font, "Ptr")
        size := Buffer(16, 0)
        DllCall("GetTextExtentPoint32W", "Ptr", hdc, "WStr", text
              , "Int", StrLen(text), "Ptr", size)
        w := NumGet(size, 0, "Int")
        DllCall("SelectObject", "Ptr", hdc, "Ptr", old)
        DllCall("DeleteObject", "Ptr", font)
        DllCall("ReleaseDC", "Ptr", 0, "Ptr", hdc)
        Hint.TextWidthCache[text] := w
        return w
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
            if (Hint.PrefixMatch(item.tag, Hint.Typed))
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
        Util.LogInfo("Hint 跳到 " x "," y "（" Hint.ProviderUsed "）")
        Hint.AcceptAndLeaveToMouse()
    }

    ; ---------- Rust 原生渲染帧 ----------
    ; 成功时 Rust 拥有当前覆盖层；失败则返回 false，由 AHK 控件路径兜底。
    ; 候选、标签、前缀匹配和跳转仍在 AHK，本方法不改变任何业务状态。
    static RenderNative(prefix := Hint.Typed) {
        if !Config.Bool("Hint", "NativeRender", 1)
            return false
        if Hint.NativeFailed || !IsObject(NativeRuntime) || !NativeRuntime.EnsureLoaded()
            return false

        if !Hint.Labels.Length {
            Hint.HideNative()
            return true
        }

        alpha := Max(40, Min(255, Config.Num("Hint", "Alpha", 232)))
        style := StrLower(Config.Get("Hint", "Style", "classic"))
        frame := []
        for i, item in Hint.Labels {
            visible := !Hint.Grid && Hint.PrefixMatch(item.tag, prefix)
            frame.Push({
                x: item.x,
                y: item.y,
                tag: item.tag,
                visible: visible,
                prefixLen: StrLen(prefix),
                paletteIndex: i - 1
            })
        }

        code := NativeRuntime.HintRenderFrame(frame, style, alpha, prefix)
        if (code = 0) {
            Hint.NativeActive := true
            return true
        }

        if (!Hint.NativeFailed) {
            Hint.NativeFailed := true
            Util.LogWarn("Hint Rust 渲染失败，本会话回退 AHK 控件："
                . (NativeRuntime.Err ? NativeRuntime.Err : "code=" code))
        }
        Hint.HideNative()
        return false
    }

    static HideNative() {
        if (Hint.NativeActive || (IsObject(NativeRuntime) && NativeRuntime.Ready)) {
            try NativeRuntime.HintRenderHide()
        }
        Hint.NativeActive := false
    }

    ; ---------- Single top-level overlay ----------
    ; A single transparent, non-activating top-level GUI contains the visible pills.
    ; This avoids one top-level window per target while retaining normal AHK controls.
    ; Built once per session: filtering only toggles control visibility, so the first
    ; keystroke no longer destroys and re-creates the whole overlay.
    static Draw() {
        Hint.StopFade()
        Hint.ClearControls()
        Hint.Gen++
        gen := Hint.Gen
        list := Hint.Labels
        if !list.Length {
            Hint.HideNative()
            if Hint.Overlay
                try Hint.Overlay.Hide()
            return
        }

        Hint.Alpha := Max(40, Min(255, Config.Num("Hint", "Alpha", 232)))
        Hint.FadeMs := Max(0, Config.Num("Hint", "ConfirmFadeMs", 300))

        if Hint.RenderNative(Hint.Typed)
            return

        minX := list[1].x, maxX := list[1].x
        minY := list[1].y, maxY := list[1].y
        maxPillW := Hint.PillWidth(list[1].tag)
        for item in list {
            minX := Min(minX, item.x), maxX := Max(maxX, item.x)
            minY := Min(minY, item.y), maxY := Max(maxY, item.y)
            maxPillW := Max(maxPillW, Hint.PillWidth(item.tag))
        }
        padX := Max(28, maxPillW // 2 + 10)
        padY := Hint.PillH // 2 + Hint.BorderW + 10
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
        try WinSetTransparent(Hint.Alpha, Hint.Overlay.Hwnd)

        spec := Hint.StyleSpec(StrLower(Config.Get("Hint", "Style", "classic")))
        border := spec.HasProp("border") ? spec.border : 1
        i := 0
        for item in list {
            if (gen != Hint.Gen)
                return

            pillW := Hint.PillWidth(item.tag)
            outerW := pillW + border * 2
            outerH := Hint.PillH + border * 2
            x := item.x - left - outerW // 2
            y := item.y - top - outerH // 2
            fg := spec.fg
            edgeColor := spec.edge
            if (spec.palette.Length) {
                pal := spec.palette[Mod(i, spec.palette.Length) + 1]
                edgeColor := pal
                if (fg = "")
                    fg := pal
            }

            rim := Hint.Overlay.Add("Text"
                , "x" x " y" y " w" outerW " h" outerH " 0x200 Background" edgeColor, "")
            try WinSetRegion("0-0 W" outerW " H" outerH " R" (outerH // 2) "-" (outerH // 2)
                , "ahk_id " rim.Hwnd)
            Hint.Controls.Push(rim)

            bg := Hint.Overlay.Add("Text"
                , "x" (x + border) " y" (y + border) " w" pillW " h" Hint.PillH
                . " 0x200 Background" spec.bg, "")
            try WinSetRegion("0-0 W" pillW " H" Hint.PillH " R" (Hint.PillH // 2)
                . "-" (Hint.PillH // 2), "ahk_id " bg.Hwnd)
            Hint.Controls.Push(bg)

            doneCtl := Hint.Overlay.Add("Text"
                , "x" (x + border) " y" (y + border) " w1 h" Hint.PillH
                . " 0x200 Background" spec.bg " c" spec.done, "")
            restCtl := Hint.Overlay.Add("Text"
                , "x" (x + border) " y" (y + border) " w1 h" Hint.PillH
                . " 0x200 Background" spec.bg " c" fg, "")
            doneCtl.SetFont("s9 bold", "Segoe UI")
            restCtl.SetFont("s9 bold", "Segoe UI")
            Hint.Controls.Push(doneCtl)
            Hint.Controls.Push(restCtl)

            item.rimCtl := rim
            item.bgCtl := bg
            item.doneCtl := doneCtl
            item.restCtl := restCtl
            item.ctl := restCtl
            item.boxX := x + border
            item.boxY := y + border
            item.pillW := pillW
            Hint.LayoutItemText(item)
            i++
        }

        ; 所有子控件构建完再一次性显示，避免大量标签一排一排冒出来。
        Hint.Overlay.Show("NA x" left " y" top " w" width " h" height)
    }

    static LayoutItemText(item) {
        if (!item.HasProp("doneCtl") || !item.HasProp("restCtl"))
            return
        parts := Hint.PrefixParts(item.tag, Hint.Typed)
        doneW := Hint.TextWidth(parts.done)
        restW := Hint.TextWidth(parts.rest)
        textX := item.boxX + Max(0, (item.pillW - doneW - restW) // 2)
        try {
            item.doneCtl.Text := parts.done
            item.restCtl.Text := parts.rest
            item.doneCtl.Move(textX, item.boxY, Max(1, doneW), Hint.PillH)
            item.restCtl.Move(textX + doneW, item.boxY, Max(1, restW), Hint.PillH)
        }
    }

    static SetItemVisible(item, visible) {
        for key in ["rimCtl", "bgCtl", "doneCtl", "restCtl"] {
            if (item.HasProp(key) && IsObject(item.%key%))
                try item.%key%.Visible := visible
        }
    }

    ; Prefix narrowing keeps the already-rendered pills and only hides the ones
    ; that dropped out, matching the visual model of narrowing a hint set.
    static Filter(prefix) {
        if (Hint.NativeActive) {
            if Hint.RenderNative(prefix)
                return
            ; 原生帧更新异常时重建 AHK 控件，避免按键后界面停在旧过滤状态。
            Hint.Draw()
            return
        }

        for item in Hint.Labels {
            visible := Hint.PrefixMatch(item.tag, prefix)
            Hint.SetItemVisible(item, visible)
            if (visible)
                Hint.LayoutItemText(item)
        }
    }

    static ClearControls() {
        for ctl in Hint.Controls
            try ctl.Destroy()
        Hint.Controls := []
    }

    static Cleanup() {
        Hint.Typed := ""
        Hint.Labels := []
        Hint.Grid := 0
        Hint.ProviderUsed := ""
        Hint.Origin := "base"
        Hint.Hwnd := 0

        ; 确认后的淡出由定时器拥有 Overlay 生命周期；模式状态可以立即复位，
        ; 但不能同步销毁正在淡出的胶囊。
        if (!Hint.Fading)
            Hint.Clear()
    }

    static AcceptAndLeaveToMouse() {
        Hint.StartAcceptFade()
        Hint.LeaveToMouse()
    }

    static StartAcceptFade() {
        canFade := Hint.NativeActive
            || (Hint.Overlay && Hint.Controls.Length)
        if (App.DryRun || Hint.FadeMs <= 0 || !canFade) {
            Hint.Fading := false
            if (Hint.NativeActive)
                Hint.HideNative()
            return
        }
        Hint.Fading := true
        Hint.FadeStart := A_TickCount
        if (!Hint.FadeTimer)
            Hint.FadeTimer := (*) => Hint.SafeFadeTick()
        SetTimer(Hint.FadeTimer, 15)
    }

    static SafeFadeTick(*) {
        Util.GuardTimer(Hint.FadeError
            , "Hint.FadeTick 淡出定时器异常已隔离，未自动停止淡出状态"
            , (*) => Hint.FadeTick())
    }

    static FadeTick() {
        if (!Hint.Fading) {
            Hint.FinishFade()
            return
        }
        if (!Hint.NativeActive && !Hint.Overlay) {
            Hint.FinishFade()
            return
        }
        t := Min(1.0, (A_TickCount - Hint.FadeStart) / Hint.FadeMs)
        alpha := Round(Hint.Alpha * (1 - t))
        if (Hint.NativeActive)
            NativeRuntime.HintRenderSetAlpha(alpha)
        else
            try WinSetTransparent(alpha, Hint.Overlay.Hwnd)
        if (t >= 1)
            Hint.FinishFade()
    }

    static FinishFade() {
        Hint.StopFade()
        Hint.Gen++
        Hint.ClearControls()
        Hint.HideNative()
        if Hint.Overlay {
            try Hint.Overlay.Hide()
            try WinSetTransparent(Hint.Alpha, Hint.Overlay.Hwnd)
        }
    }

    static StopFade() {
        if (Hint.FadeTimer) {
            try SetTimer(Hint.FadeTimer, 0)
            Hint.FadeTimer := 0
        }
        Hint.Fading := false
        if (Hint.Overlay)
            try WinSetTransparent(Hint.Alpha, Hint.Overlay.Hwnd)
    }

    static CancelFade(hide := true) {
        Hint.StopFade()
        if (hide) {
            Hint.Gen++
            Hint.ClearControls()
            Hint.HideNative()
            if Hint.Overlay
                try Hint.Overlay.Hide()
        }
    }

    static Clear() {
        Hint.StopFade()
        Hint.Gen++
        Hint.ClearControls()
        Hint.HideNative()
        if Hint.Overlay
            try Hint.Overlay.Hide()
    }
}

Modules.Register(Hint)

