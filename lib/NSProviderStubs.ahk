class NSProviderIA2 {
    Name := "IAccessible2"
    Probe(target, allowWrite := false) => NativeSelection.EmptyResult(this.Name, "当前原型未接入 IA2 COM；不代表目标应用不支持 IA2")
}

class NSProviderBrowser {
    Name := "BrowserBridge"
    Probe(target, allowWrite := false) => NativeSelection.EmptyResult(this.Name, "浏览器扩展与 Native Messaging Host 尚未接入")
}

