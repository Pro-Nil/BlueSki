//! Saved routines: up to six built-in commands run by name, with optional `{blanks}` filled in each time.
use super::command::{plan, Command, Ctx};
use super::redact::redact;
use super::store::{id, now, File};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::Path;
use std::sync::{LazyLock, Mutex};

pub const MAX_STEPS: usize = 6;
static BLANK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\{([a-zA-Z0-9_]+)\}").unwrap());
static PAIR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"([a-zA-Z0-9_]+)=(?:"([^"]*)"|'([^']*)'|(\S+))"#).unwrap());

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Routine {
    pub id: String,
    pub name: String,
    pub steps: Vec<String>,
    pub created: u64,
    pub runs: u32,
}

impl Routine {
    pub fn blanks(&self) -> Vec<String> {
        let mut out: Vec<String> = Vec::new();
        for s in &self.steps {
            for m in BLANK.captures_iter(s) {
                if !out.contains(&m[1].to_owned()) {
                    out.push(m[1].to_owned());
                }
            }
        }
        out
    }

    fn values(&self, raw: &str) -> HashMap<String, String> {
        let mut map: HashMap<String, String> = PAIR.captures_iter(raw)
            .filter_map(|m| Some((m[1].to_lowercase(), m.get(2).or(m.get(3)).or(m.get(4))?.as_str().to_owned())))
            .collect();
        // With one blank, its name can be left out: "run routine lookup cats".
        if let ([only], true, false) = (&self.blanks()[..], map.is_empty(), raw.trim().is_empty()) {
            map.insert(only.to_lowercase(), raw.trim().to_owned());
        }
        map
    }

    fn fill(&self, raw: &str, ctx: &Ctx) -> Result<Vec<Command>, String> {
        let values = self.values(raw);
        let mut out = Vec::new();
        for step in &self.steps {
            let mut missing = None;
            // One pass, so a value that itself contains `{x}` is never expanded again.
            let filled = BLANK.replace_all(step, |m: &regex::Captures| {
                let v = values.get(&m[1].to_lowercase()).map(|v| v.replace(['\r', '\n'], " ").trim().to_owned()).filter(|v| !v.is_empty());
                v.unwrap_or_else(|| { missing.get_or_insert(m[1].to_owned()); String::new() })
            });
            if let Some(m) = missing {
                return Err(format!("“{}” needs a value for {m}. For example: run routine {} {m}=value", self.name, self.name));
            }
            let cmds = plan(&filled, ctx);
            if cmds.is_empty() {
                return Err(bad(&filled));
            }
            out.extend(cmds);
        }
        if out.len() > MAX_STEPS { Err(TOO_MANY.into()) } else { Ok(out) }
    }
}

const TOO_MANY: &str = "A routine can have at most six steps.";
fn bad(step: &str) -> String {
    format!("I don’t understand this step: “{step}”. Use built-in commands such as “open Notepad”.")
}

pub struct Routines {
    file: File,
    items: Mutex<Vec<Routine>>,
}

impl Routines {
    pub fn open(dir: &Path) -> Self {
        let file = File::new(dir, "routines.json");
        let items = file.load();
        Self { file, items: Mutex::new(items) }
    }
    pub fn all(&self) -> Vec<Routine> {
        let mut v = self.items.lock().unwrap().clone();
        v.sort_by_key(|r| r.name.to_lowercase());
        v
    }

    /// Saves a new routine, or replaces the one with the same name.
    pub fn save(&self, name: &str, steps: &[String]) -> Result<Routine, String> {
        let name = name.trim().to_owned();
        if name.is_empty() {
            return Err("Give the routine a name.".into());
        }
        let steps: Vec<String> = steps.iter().map(|s| redact(s.trim())).filter(|s| !s.is_empty()).collect();
        if steps.is_empty() {
            return Err("Add at least one step.".into());
        }
        if steps.len() > MAX_STEPS {
            return Err(TOO_MANY.into());
        }
        let any = Ctx { loose: true, ..Ctx::default() };
        for s in &steps {
            if plan(&BLANK.replace_all(s, "sample"), &any).is_empty() {
                return Err(bad(s));
            }
        }
        let mut v = self.items.lock().unwrap();
        let saved = match v.iter_mut().find(|r| r.name.to_lowercase() == name.to_lowercase()) {
            Some(r) => {
                (r.name, r.steps) = (name, steps);
                r.clone()
            }
            None => {
                v.push(Routine { id: id(), name, steps, created: now(), runs: 0 });
                v.last().unwrap().clone()
            }
        };
        self.file.save(&*v)?;
        Ok(saved)
    }

    pub fn remove(&self, id: &str) -> Result<(), String> {
        let mut v = self.items.lock().unwrap();
        v.retain(|r| r.id != id);
        self.file.save(&*v)
    }

    /// The commands for "run routine NAME …" or just the routine's name. `None` when it is about something else.
    pub fn find(&self, input: &str, ctx: &Ctx) -> Option<Result<(String, Vec<Command>), String>> {
        let input = input.trim();
        let (rest, asked) = ["run routine ", "routine "].iter()
            .find_map(|p| super::visit::strip_prefix_ci(input, p).map(|r| (r.trim(), true)))
            .unwrap_or((input, false));
        let low = rest.to_lowercase();
        let mut v = self.items.lock().unwrap();
        // Longest name first, so "morning" cannot hide "morning work".
        let mut order: Vec<usize> = (0..v.len()).collect();
        order.sort_by_key(|i| std::cmp::Reverse(v[*i].name.chars().count()));
        for i in order {
            let name = v[i].name.to_lowercase();
            let tail = match low.strip_prefix(&name) {
                Some("") => "",
                Some(t) if t.starts_with(' ') => super::visit::strip_prefix_ci(rest, &v[i].name).unwrap_or("").trim(),
                _ => continue,
            };
            if !asked && !tail.is_empty() && v[i].blanks().is_empty() {
                continue;
            }
            let found = v[i].fill(tail, ctx);
            if found.is_ok() {
                v[i].runs += 1;
                let _ = self.file.save(&*v);
            }
            return Some(found.map(|c| (v[i].name.clone(), c)));
        }
        asked.then(|| Err(format!("There’s no routine called “{rest}”.")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn store() -> (Routines, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!("bsk-routines-{}", id()));
        (Routines::open(&dir), dir)
    }
    fn s(v: &[&str]) -> Vec<String> { v.iter().map(|x| x.to_string()).collect() }

    #[test]
    fn runs_by_name_with_values() {
        let (r, dir) = store();
        r.save("Morning", &s(&["open Notepad", "type hello, world"])).unwrap();
        r.save("Morning work", &s(&["open Excel"])).unwrap();
        r.save("Note", &s(&["type {what}"])).unwrap();
        let loose = Ctx { loose: true, ..Ctx::default() };
        let go = |t: &str| r.find(t, &loose);
        assert_eq!(go("run routine morning").unwrap().unwrap().1, vec![Command::Open("Notepad".into()), Command::Type("hello, world".into())]);
        assert_eq!(go("morning work").unwrap().unwrap().1, vec![Command::Open("Excel".into())]);
        assert!(go("morning coffee ideas").is_none(), "extra words mean something else");
        assert_eq!(go("run routine note {what} é").unwrap().unwrap().1, vec![Command::Type("{what} é".into())], "values are not expanded again");
        assert_eq!(go("note what=\"two words\"").unwrap().unwrap().1, vec![Command::Type("two words".into())]);
        assert!(go("run routine note").unwrap().is_err());
        assert!(go("run routine nothing").unwrap().is_err() && go("scroll down").is_none());
        let saved = std::fs::read_to_string(dir.join("routines.json")).unwrap();
        assert!(!saved.contains("two words") && Routines::open(&dir).all().len() == 3);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn refuses_steps_it_cannot_run() {
        let (r, dir) = store();
        for (n, steps) in [("", s(&["open Notepad"])), ("a", vec![]), ("a", s(&["make me rich"])), ("a", s(&["scroll down"; 7]))] {
            assert!(r.save(n, &steps).is_err(), "{n} {steps:?}");
        }
        r.save("A", &s(&["scroll down"])).unwrap();
        r.save("a", &s(&["scroll up"])).unwrap();
        assert_eq!(r.all().len(), 1);
        r.remove(&r.all()[0].id).unwrap();
        assert!(r.all().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
