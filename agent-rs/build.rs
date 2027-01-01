fn main() {
    #[cfg(target_os = "windows")]
    {
        let mut res = winres::WindowsResource::new();
        res.set("ProductName", "DeskCraft Host Agent");
        res.set("FileDescription", "DeskCraft Cross-Platform Remote Desktop Host");
        res.set("CompanyName", "mofinnear / DeskCraft");
        res.set("LegalCopyright", "MIT License — mofinnear & DeskCraft Contributors");
        res.set("OriginalFilename", "deskcraft-agent-windows-x86_64.exe");
        res.set("InternalName", "deskcraft-agent");
        let _ = res.compile();
    }
}
