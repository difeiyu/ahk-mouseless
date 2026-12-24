; lib/HintProviders.ahk —— Hint candidate providers
;
; Contract: Collect(provider, hwnd) -> [{x, y, el}]
; UIA preserves its element object; Segment returns el=0.
; This layer does not assign tags, draw overlays, or change application modes.

class HintProviders {
    static Collect(name, hwnd) {
        switch StrLower(name) {
            case "uia":
                return HintProviders.UIA(hwnd)
            case "segment":
                return HintProviders.Segment(hwnd)
            default:
                throw Error("未知 Hint Provider：" name)
        }
    }

    static UIA(hwnd) {
        if (!hwnd || !WinExist("ahk_id " hwnd))
            return []

        root := UIA.ElementFromHandle(hwnd)
        els := root.FindElements({or: [
            {Type: "Button"}, {Type: "Link"}, {Type: "MenuItem"},
            {Type: "TabItem"}, {Type: "CheckBox"}, {Type: "RadioButton"},
            {Type: "Edit"}, {Type: "ComboBox"}, {Type: "ListItem"}
        ]})
        if (!IsObject(els) || !els.Length)
            return []

        out := []
        for el in els {
            try {
                if (el.IsOffscreen || !el.IsEnabled)
                    continue
                br := el.BoundingRectangle
                w := br.r - br.l, h := br.b - br.t
                if (w < 4 || h < 4)
                    continue
                out.Push({x: br.l + w // 2, y: br.t + h // 2, w: w, h: h, el: el})
            } catch {
                ; A stale or inaccessible element must not abort the full enumeration.
            }
        }
        return out
    }

    static Segment(hwnd) {
        if (!hwnd || !WinExist("ahk_id " hwnd))
            return []

        dll := Config.Get("Hint", "SegmentDll", "segment.dll")
        if !Segment.Init(dll)
            throw Error("segment.dll 初始化失败：" Segment.DllPath)

        mode := StrLower(Config.Get("Hint", "SegmentMode", "controls"))
        if !InList(["words", "phrases", "controls"], mode)
            mode := "controls"

        scale := Config.Num("Hint", "SegmentScale", 1.0)
        result := Segment.Detect(mode, "window", hwnd, 0, scale)
        out := []
        for target in result["targets"]
            out.Push({x: target["center_x"], y: target["center_y"], w: target["width"], h: target["height"], el: 0})
        return out
    }
}

