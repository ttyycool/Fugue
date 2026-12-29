//! Read command metadata only. Never execute a command or load the skill body.
use super::{Command, Source};
use std::{
    collections::{HashMap, HashSet},
    fs,
    io::Read,
    path::{Path, PathBuf},
};

#[derive(Default)]
struct Metadata {
    name: Option<String>,
    description: Option<String>,
    hint: Option<String>,
    hidden: bool,
}

fn metadata(path: &Path) -> Metadata {
    let mut meta = Metadata::default();
    let mut data = Vec::new();
    if fs::File::open(path)
        .and_then(|f| f.take(8192).read_to_end(&mut data))
        .is_err()
    {
        return meta;
    }
    let data = String::from_utf8_lossy(&data);
    let mut lines = data.trim_start_matches('\u{feff}').lines().peekable();
    if lines.peek().is_some_and(|s| s.trim() == "---") {
        lines.next();
        while let Some(line) = lines.next() {
            if line.trim() == "---" {
                break;
            }
            if line.starts_with(char::is_whitespace) {
                continue;
            }
            let Some((key, rest)) = line.split_once(':') else {
                continue;
            };
            let rest = rest.trim();
            let value = rest
                .strip_prefix('"')
                .and_then(|s| s.strip_suffix('"'))
                .or_else(|| rest.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                .unwrap_or(rest);
            let value = if matches!(value, "|" | ">" | "|-" | ">-") {
                let mut parts = Vec::new();
                while let Some(part) = lines.next_if(|s| s.starts_with([' ', '\t'])) {
                    parts.push(part.trim())
                }
                parts.join(" ")
            } else {
                value.to_owned()
            };
            if value.is_empty() {
                continue;
            }
            match key.trim().to_ascii_lowercase().as_str() {
                "name" => meta.name = Some(value),
                "description" => meta.description = Some(value),
                "argument-hint" => meta.hint = Some(value),
                "user-invocable" => meta.hidden = value.eq_ignore_ascii_case("false"),
                _ => {}
            }
        }
    }
    if meta.description.is_none() {
        meta.description = lines
            .map(str::trim)
            .find(|s| !s.is_empty())
            .map(|s| s.trim_matches(['#', ' ']).into())
    }
    meta
}

fn entries(dir: &Path) -> Vec<PathBuf> {
    let mut paths: Vec<_> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
        .map(|e| e.path())
        .collect();
    paths.sort();
    paths
}

fn command(name: &str, meta: Metadata, source: &Source, cursor: bool) -> Option<Command> {
    let name = match source {
        Source::Plugin(p) => format!("{p}:{name}"),
        _ => name.into(),
    };
    if name.trim().is_empty() || name.contains(char::is_control) {
        return None;
    }
    let description = meta
        .description
        .or_else(|| cursor.then(|| meta.name.unwrap_or_else(|| name.clone())))
        .unwrap_or_default();
    Some(Command {
        name,
        description,
        hint: meta.hint,
        source: source.clone(),
    })
}

fn files(dir: &Path, source: &Source, cursor: bool) -> Vec<Command> {
    let mut pending = vec![dir.to_owned()];
    let mut out = Vec::new();
    let mut visited = HashSet::new();
    while let Some(folder) = pending.pop() {
        let Ok(real) = folder.canonicalize() else {
            continue;
        };
        if !visited.insert(real) {
            continue;
        }
        for path in entries(&folder) {
            if !cursor && path.is_dir() && !path.is_symlink() {
                pending.push(path);
                continue;
            }
            if path.extension().is_some_and(|e| e == "md") && path.is_file() {
                if let Some(c) = command(
                    &path.file_stem().unwrap().to_string_lossy(),
                    metadata(&path),
                    source,
                    cursor,
                ) {
                    out.push(c)
                }
            }
            if !cursor && out.len() >= 200 {
                pending.clear();
                break;
            }
        }
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    out
}

fn plugins(dir: &Path) -> Vec<(PathBuf, Source)> {
    use serde_json::Value;
    fn read(path: PathBuf) -> Value {
        fs::read(path)
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok())
            .unwrap_or_default()
    }
    let settings = read(dir.join("settings.json"));
    let installed = read(dir.join("plugins/installed_plugins.json"));
    let plugins = installed.get("plugins").unwrap_or(&installed);
    let mut result = Vec::new();
    for (id, on) in settings["enabledPlugins"].as_object().into_iter().flatten() {
        if on != true {
            continue;
        }
        let info = &plugins[id];
        let Some(path) = info.get(0).unwrap_or(info)["installPath"].as_str() else {
            continue;
        };
        let p = PathBuf::from(path);
        if p.is_absolute() {
            result.push((p, Source::Plugin(id.split('@').next().unwrap().into())))
        }
    }
    result
}

fn claude(cwd: &Path, home: Option<&Path>) -> Vec<Command> {
    let mut roots = vec![(cwd.join(".claude"), Source::Project)];
    if let Some(home) = home {
        let root = home.join(".claude");
        roots.push((root.clone(), Source::User));
        roots.extend(plugins(&root));
    }
    let mut result = Vec::new();
    let mut seen = HashSet::new();
    for (dir, source) in roots {
        let cmds = files(&dir.join("commands"), &source, false);
        let skills = entries(&dir.join("skills"))
            .into_iter()
            .filter_map(|folder| {
                let file = folder.join("SKILL.md");
                if !file.is_file() {
                    return None;
                }
                let mut meta = metadata(&file);
                if meta.hidden {
                    return None;
                }
                let name = meta
                    .name
                    .take()
                    .unwrap_or_else(|| folder.file_name().unwrap().to_string_lossy().into_owned());
                command(&name, meta, &source, false)
            });
        result.extend(
            cmds.into_iter()
                .chain(skills)
                .filter(|c| seen.insert(c.name.clone())),
        );
    }
    result
}

fn skill_files(root: &Path, user: bool, seen: &mut HashSet<PathBuf>) -> Vec<PathBuf> {
    let mut files = Vec::new();
    let Ok(base) = root.canonicalize() else {
        return files;
    };
    let mut visited = HashSet::new();
    let mut stack = vec![(root.to_owned(), 0, false)];
    while let Some((dir, depth, external)) = stack.pop() {
        let Ok(real) = dir.canonicalize() else {
            continue;
        };
        if (!external && !real.starts_with(&base)) || !visited.insert(real) {
            continue;
        }
        for path in entries(&dir) {
            let name = path.file_name().unwrap().to_string_lossy();
            if path.is_dir() {
                if depth < 10
                    && !matches!(
                        name.as_ref(),
                        "node_modules" | "__pycache__" | "dist" | "build"
                    )
                {
                    let link = user && path.is_symlink();
                    stack.push((path, depth + 1, link))
                }
            } else if name == "SKILL.md" && path.is_file() {
                let Ok(real) = path.canonicalize() else {
                    continue;
                };
                if ((external && !path.is_symlink()) || real.starts_with(&base))
                    && seen.insert(real)
                {
                    files.push(path)
                }
            }
        }
    }
    files.sort();
    files
}

#[derive(Default)]
struct Ordered {
    slots: HashMap<String, usize>,
    list: Vec<Command>,
}
impl Ordered {
    fn set(&mut self, c: Command) {
        if let Some(&i) = self.slots.get(&c.name) {
            self.list[i] = c
        } else {
            self.slots.insert(c.name.clone(), self.list.len());
            self.list.push(c)
        }
    }
}

fn cursor(cwd: &Path, home: Option<&Path>) -> Vec<Command> {
    let mut cmds = Ordered::default();
    let mut skills = Ordered::default();
    let mut roots = Vec::new();
    if let Some(home) = home {
        roots.push((home.join(".cursor/skills-cursor"), Source::Builtin))
    }
    for (dir, source) in [(cwd, Source::Project)]
        .into_iter()
        .chain(home.map(|p| (p, Source::User)))
    {
        for sub in [".claude/commands", ".cursor/commands"] {
            for c in files(&dir.join(sub), &source, true) {
                cmds.set(c)
            }
        }
        for sub in [".cursor", ".claude", ".codex", ".grok", ".agents"] {
            roots.push((dir.join(sub).join("skills"), source.clone()))
        }
    }
    let mut seen = HashSet::new();
    for (root, source) in roots {
        let files = skill_files(&root, matches!(source, Source::User), &mut seen);
        let mut counts = HashMap::new();
        for file in &files {
            if let Some(folder) = file.parent().and_then(Path::file_name) {
                *counts.entry(folder).or_insert(0) += 1;
            }
        }
        let mut names = HashSet::new();
        for file in &files {
            let folder = file.parent().unwrap();
            let Some(name) = folder.file_name() else {
                continue;
            };
            let base = if counts[name] > 1 {
                folder
                    .strip_prefix(&root)
                    .unwrap_or(folder)
                    .to_string_lossy()
                    .replace(['\\', '/'], "-")
            } else {
                name.to_string_lossy().into_owned()
            };
            let mut id = base.clone();
            let mut n = 2;
            while !names.insert(id.clone()) {
                id = format!("{base}-{n}");
                n += 1
            }
            let meta = metadata(file);
            if !meta.hidden {
                if let Some(c) = command(&id, meta, &source, true) {
                    skills.set(c)
                }
            }
        }
    }
    cmds.list.extend(
        skills
            .list
            .into_iter()
            .filter(|c| !cmds.slots.contains_key(&c.name)),
    );
    cmds.list
}

pub(super) fn scan(cli: &str, cwd: &Path, home: Option<&Path>) -> Vec<Command> {
    match cli {
        "claude" => claude(cwd, home),
        "cursor" => cursor(cwd, home),
        _ => Vec::new(),
    }
}
