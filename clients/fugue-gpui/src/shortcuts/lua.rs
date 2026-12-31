//! The same bounded configuration VM and keymap prelude as LuaConfiguration.swift.
//! No script host or process execution adapters are installed in this VM.
use serde_json::Value;
use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr::NonNull;
type Parser = unsafe extern "C" fn(*const c_char, *mut c_char, usize) -> c_int;
extern "C" {
    fn fugue_lua_create(parser: Parser) -> *mut c_void;
    fn fugue_lua_destroy(s: *mut c_void);
    fn fugue_lua_load(
        s: *mut c_void,
        prelude: *const c_char,
        path: *const c_char,
        dir: *const c_char,
    ) -> *const c_char;
    fn fugue_lua_call(
        s: *mut c_void,
        callback: c_int,
        context: *const c_char,
        args: *const c_char,
        event: *const c_char,
        action: c_int,
    ) -> *const c_char;
    fn fugue_lua_error(s: *mut c_void) -> *const c_char;
}
unsafe extern "C" fn parse(input: *const c_char, output: *mut c_char, len: usize) -> c_int {
    if input.is_null() || output.is_null() || len == 0 {
        return 0;
    }
    // CLua lends a NUL-terminated string and a separate writable buffer.
    let result = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|_| "Invalid UTF-8 key".to_owned())
        .and_then(super::canonical);
    let (valid, text) = match result {
        Ok(key) if key.len() < len => (1, key),
        Ok(_) => (0, "Key too long".into()),
        Err(e) => (0, e),
    };
    let n = text.len().min(len - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(text.as_ptr(), output.cast(), n);
        *output.add(n) = 0;
    }
    valid
}

#[derive(Debug)]
pub(super) struct Vm(NonNull<c_void>);
// There is no thread-local host. Ownership may pass from the loader to the
// window thread. Calls and destruction require exclusive access.
unsafe impl Send for Vm {}
impl Drop for Vm {
    fn drop(&mut self) {
        unsafe { fugue_lua_destroy(self.0.as_ptr()) }
    }
}
impl Vm {
    fn decode(&self, p: *const c_char) -> Result<Value, String> {
        if p.is_null() {
            let error = unsafe { CStr::from_ptr(fugue_lua_error(self.0.as_ptr())) };
            return Err(error.to_string_lossy().into_owned());
        }
        let bytes = unsafe { CStr::from_ptr(p) }.to_bytes();
        if bytes.len() > 4 * 1024 * 1024 {
            return Err("Configuration result exceeds 4 MiB".into());
        }
        serde_json::from_slice(bytes).map_err(|e| e.to_string())
    }
    pub(super) fn load(file: &Path) -> Result<(Self, Value), String> {
        const PRELUDE: &str = concat!(
            include_str!("../../../../shared/resources/LuaConfig/common.lua"),
            "\n",
            include_str!("../../../../shared/resources/LuaConfig/keymap.lua"),
            "\0"
        );
        let path = |p: &Path| {
            CString::new(p.to_string_lossy().replace('\\', "/")).map_err(|e| e.to_string())
        };
        let name = path(file)?;
        let dir = path(file.parent().ok_or("Missing configuration directory")?)?;
        let vm = Self(
            NonNull::new(unsafe { fugue_lua_create(parse) })
                .ok_or("Cannot allocate Lua configuration")?,
        );
        let doc = vm.decode(unsafe {
            fugue_lua_load(
                vm.0.as_ptr(),
                PRELUDE.as_ptr().cast(),
                name.as_ptr(),
                dir.as_ptr(),
            )
        })?;
        Ok((vm, doc))
    }
    pub(super) fn call(
        &mut self,
        id: i32,
        is_action: bool,
        context: &Value,
        args: &Value,
        event: &Value,
    ) -> Result<Value, String> {
        let context = expression(context)?;
        let args = expression(args)?;
        let event = expression(event)?;
        self.decode(unsafe {
            fugue_lua_call(
                self.0.as_ptr(),
                id,
                context.as_ptr(),
                args.as_ptr(),
                event.as_ptr(),
                is_action as i32,
            )
        })
    }
}

pub(crate) fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for ch in s.chars() {
        match ch {
            '"' | '\\' => {
                out.push('\\');
                out.push(ch);
            }
            c if c.is_ascii_control() => out.push_str(&format!("\\{:03}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}
pub(super) fn expression(value: &Value) -> Result<CString, String> {
    fn encode(v: &Value) -> String {
        match v {
            Value::String(s) => quote(s),
            Value::Null => "nil".into(),
            Value::Array(items) => format!(
                "{{{}}}",
                items.iter().map(encode).collect::<Vec<_>>().join(",")
            ),
            Value::Object(items) => format!(
                "{{{}}}",
                items
                    .iter()
                    .map(|(k, v)| format!("[{}]={}", quote(k), encode(v)))
                    .collect::<Vec<_>>()
                    .join(",")
            ),
            _ => v.to_string(),
        }
    }
    CString::new(encode(value)).map_err(|e| e.to_string())
}
