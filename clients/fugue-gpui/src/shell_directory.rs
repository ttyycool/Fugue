//! PowerShell changes $PWD independently of the Win32 process directory.
//! Watch the OSC 7 emitted by fugue-pty at a new prompt, including split reads.
#[derive(Default)]
pub struct ShellDirectory {
    matched: usize,
    uri: Vec<u8>,
}
impl ShellDirectory {
    pub fn feed(&mut self, bytes: &[u8]) -> Option<String> {
        const PREFIX: &[u8] = b"\x1b]7;";
        let mut last = None;
        for &b in bytes {
            if self.matched < PREFIX.len() {
                self.matched = if b == PREFIX[self.matched] {
                    self.matched + 1
                } else {
                    usize::from(b == 0x1b)
                };
                continue;
            }
            if b == 7 || b == 0x1b {
                if let Some(path) = decode(&self.uri) {
                    last = Some(path);
                }
                self.matched = usize::from(b == 0x1b);
                self.uri.clear();
            } else if b < 32 || self.uri.len() >= 32768 {
                self.matched = 0;
                self.uri.clear();
            } else {
                self.uri.push(b);
            }
        }
        last
    }
}
fn decode(uri: &[u8]) -> Option<String> {
    let raw = std::str::from_utf8(uri).ok()?;
    // EscapeUriString in the PowerShell hook leaves '#' and '?' unescaped.
    let url = url::Url::parse(&raw.replace('#', "%23").replace('?', "%3F")).ok()?;
    if url.scheme() != "file" || url.host().is_some() || url.path().starts_with("//") {
        return None;
    }
    let path = url.to_file_path().ok()?;
    let text = path.to_str()?;
    if !path.is_absolute() || text.chars().any(char::is_control) {
        return None;
    }
    #[cfg(windows)]
    if !matches!(path.components().next(),Some(std::path::Component::Prefix(p)) if matches!(p.kind(),std::path::Prefix::Disk(_)))
    {
        return None;
    }
    Some(text.to_owned())
}

#[cfg(all(windows, test))]
mod tests {
    use super::*;
    #[test]
    fn fragmented_local_prompt() {
        let mut cwd = ShellDirectory::default();
        assert!(cwd.feed(b"output\x1b]7;file://local").is_none());
        assert_eq!(
            cwd.feed(b"host/C:/my%20work/%E6%B5%8B#1\x07\x1b]133;A\x07")
                .as_deref(),
            Some(r"C:\my work\测#1")
        );
        assert!(cwd.feed(b"\x1b]7;file://host/share/work\x07").is_none());
        assert!(cwd.feed(b"\x1b]7;file:///C:/a%00b\x07").is_none());
        assert_eq!(
            cwd.feed(b"\x1b]7;file:///D:/project\x1b\\").as_deref(),
            Some(r"D:\project")
        );
    }
}
