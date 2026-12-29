use super::*;

/// The core keeps bookmarks, history and autofill. Return the structured
/// layout to Browser::import and the cookies to the destination's cookie jar.
pub(super) fn run(ask: &Ask, method: &str, p: &Value) -> Result<Value> {
    if matches!(method, "import.sources" | "import.summary") {
        return Ok(ask(method, p.clone())?);
    }
    let profile = p["profile"]
        .as_str()
        .ok_or("Choose a profile to import into.")?;
    Uuid::parse_str(profile).map_err(|_| "Choose a profile to import into.")?;
    let mut read = match method {
        "import.pick" | "import.file" => {
            let Some(path) = file(p, method) else {
                return Ok(Value::Null);
            };
            // Safari exports can contain plain text passwords. TempDir drops
            // immediately after the synchronous call, including on failure.
            let unpacked = if path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("zip"))
            {
                Some(
                    archive::unpack(fs::File::open(&path)?)
                        .map_err(|_| "Couldn’t unpack the browser export.")?,
                )
            } else {
                None
            };
            let source = unpacked.as_ref().map_or(path.as_path(), |tmp| tmp.path());
            let read = ask("import.file", json!({"path":source,"profile":profile}))?;
            if read["counts"].as_object().is_none_or(|m| m.is_empty())
                && read["cookies"].is_null()
                && read["layout"].is_null()
                && read["open"].is_null()
            {
                return Err("There’s nothing to import in this file. Choose a bookmarks HTML file, passwords CSV, cookies.txt or an exported ZIP.".into());
            }
            read
        }
        "import.run" => ask(method, p.clone())?,
        _ => return Err("Unknown import request.".into()),
    };
    if !read["counts"].is_object() {
        return Err("Couldn’t read the import result.".into());
    }
    read["profile"] = json!(profile);
    if !read["problems"].is_array() {
        read["problems"] = json!([]);
    }
    if !read["cookies"].is_array() {
        read["cookies"] = json!([]);
    }
    let open = &read["open"];
    let tabs = array(&open["pinned"])
        .iter()
        .chain(
            array(&open["groups"])
                .iter()
                .flat_map(|g| array(&g["tabs"])),
        )
        .chain(array(&open["tabs"]))
        .cloned()
        .collect();
    read["tabs"] = Value::Array(tabs);
    Ok(read)
}
