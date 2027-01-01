fn main() {
    #[cfg(target_os = "windows")]
    {
        println!("cargo:rerun-if-changed=../assets/DeskCraft.ico");
        let mut res = winres::WindowsResource::new();
        res.set_icon("../assets/DeskCraft.ico");
        res.set("ProductName", "DeskCraft Host Agent");
        res.set("FileDescription", "DeskCraft Cross-Platform Remote Desktop Host");
        res.set("CompanyName", "mofinnear / DeskCraft");
        res.set("LegalCopyright", "MIT License — mofinnear & DeskCraft Contributors");
        res.set("OriginalFilename", "deskcraft-agent-windows-x86_64.exe");
        res.set("InternalName", "deskcraft-agent");
        res.set_manifest(
            r#"<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0" xmlns:asmv3="urn:schemas-microsoft-com:asm.v3">
  <asmv3:application>
    <asmv3:windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2</dpiAwareness>
    </asmv3:windowsSettings>
  </asmv3:application>
</assembly>"#,
        );
        let _ = res.compile();
    }
}
