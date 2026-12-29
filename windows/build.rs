fn main() {
    println!("cargo:rerun-if-env-changed=TUFF_VERSION");
    let version =
        std::env::var("TUFF_VERSION").unwrap_or_else(|_| env!("CARGO_PKG_VERSION").into());
    println!("cargo:rustc-env=TUFF_VERSION={version}");
    #[cfg(windows)]
    {
        println!("cargo:rerun-if-changed=Tuff.App/Tuff.ico");
        println!("cargo:rerun-if-changed=Tuff.App/app.manifest");
        winresource::WindowsResource::new()
            .set_icon("Tuff.App/Tuff.ico")
            .set_manifest_file("Tuff.App/app.manifest")
            .set("ProductName", "Tuff")
            .set("FileDescription", "Tuff")
            .set("CompanyName", "Tuff")
            .set("ProductVersion", &version)
            .set("FileVersion", &version)
            .compile_for("Tuff")
            .expect("compile Windows resources");
    }
}
