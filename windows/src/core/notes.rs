//! A short note per app, given to the brain only while that app is in front.
use super::redact::redact;
use super::store::{now, File};
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::sync::Mutex;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Note {
    /// The program's file name, which stays the same when the window title changes.
    pub exe: String,
    pub app: String,
    pub note: String,
    pub updated: u64,
}

pub struct Notes {
    file: File,
    items: Mutex<Vec<Note>>,
}

impl Notes {
    pub fn open(dir: &Path) -> Self {
        let file = File::new(dir, "app-notes.json");
        let items = file.load();
        Self { file, items: Mutex::new(items) }
    }
    pub fn all(&self) -> Vec<Note> {
        let mut v = self.items.lock().unwrap().clone();
        v.sort_by_key(|n| n.app.to_lowercase());
        v
    }
    pub fn get(&self, exe: &str) -> Option<String> {
        self.items.lock().unwrap().iter().find(|n| n.exe.eq_ignore_ascii_case(exe)).map(|n| n.note.clone())
    }
    /// An empty note removes it.
    pub fn set(&self, exe: &str, app: &str, note: &str) -> Result<(), String> {
        let exe = exe.trim().to_lowercase();
        if exe.is_empty() {
            return Err("Click the app you want to add a note for first.".into());
        }
        let note: String = redact(note.trim()).chars().take(500).collect();
        let mut v = self.items.lock().unwrap();
        v.retain(|n| n.exe != exe);
        if !note.is_empty() {
            v.push(Note { exe, app: app.trim().to_owned(), note, updated: now() });
        }
        self.file.save(&*v)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notes_are_kept_per_app_and_cleaned() {
        let dir = std::env::temp_dir().join(format!("bsk-notes-{}", super::super::store::id()));
        let n = Notes::open(&dir);
        n.set("Blender.EXE", "Blender", "Press S to scale. sk-proj-abcdefgh12345678").unwrap();
        let again = Notes::open(&dir);
        let got = again.get("blender.exe").unwrap();
        assert!(got.starts_with("Press S to scale.") && !got.contains("abcdefgh"));
        assert_eq!(again.get("notepad.exe"), None);
        again.set("blender.exe", "Blender", &"é".repeat(900)).unwrap();
        assert_eq!(again.get("blender.exe").unwrap().chars().count(), 500);
        again.set("blender.exe", "Blender", " ").unwrap();
        assert!(again.all().is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
